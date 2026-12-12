(import native_tool_config_core as native_tools)
(import package_lock_core as package_edit)
(import package_profile_core as pkg_profile)
(import package_dep_core)
(import compiler_target_cfg_core as target_cfg)
(import cli_option_core as cli_option)

;; compiler_load.tl - Shared selfhost compiler source/import loader.
(import stdlib.clone as clone_gen)
(import stdlib.iterator)
(import stdlib.arena)
(import stdlib.byte_buf)
(import stdlib.crypto_sha256 as manifest_sha256)
(import stdlib.io)
(import compiler_parse_core as parser)
(cfg
  compiler-dependency-audit
  (import compiler_dependency_trace as dependency_trace))
(import compiler_ast_types as ast)
(import compiler_builtin_ids as cbi)
(import compiler_diagnostic as cdiag)
(import lex as lexer)
(import read as reader)
(import compiler_intern as ci)
(import compiler_intern_state as cis)
(import compiler_cfg_core as cfg_core)
(import compiler_tli_codec as tli_codec)
(import compiler_tli_hydrate as tli_hydrate)
(import sym_i64_env)
(import stdlib.fs)
(import stdlib.hashmap)
(import (hashmap.hashmap i64 i64) as load_i64_i64_map)
(import (hashmap.hashmap String i64) as load_path_map)
(import stdlib.vector)
(import (vector.vector String) as svec)
(import compiler_embedded_stdlib as ces)
(import compiler_lzss as lzss)
(import stdlib.string)
(import stdlib.string_utf8 as utf8)
(import stdlib.str_cat_runtime as str_cat)
(import token)
(import lint_config_schema as lint_schema)
(import (vector.vector lint_schema.SpannedLintDeclaration core) as lint_decls)
(import lint_core)
(import tlci_core as tlci)
(import tlci_loader as tlci_loader_support)
(import compiler_owned_view as owned_view)
(import compiler_source_overlay as source_overlay)
(import package_cache_core)

(defmacro (compiler-load-global-shared-view [place : Expr]) : Expr
  `(unsafe
    (ptr-read (ptr-addr-of ,place))))

(defmacro (compiler-load-global-array-element-shared-view
  [items : Expr]
  [index : Expr]) : Expr
  `(unsafe
    (ptr-read (ptr-offset (__tl_array-data ,items) ,index))))

;; CompilerProfileState slot 350 is the load lifetime ledger's exact source
;; payload count. The active loader session already owns an explicit interner
;; whose profile-metrics address names that job's storage, so this adds no
;; process-global counter and no field/allocation to ordinary loader state.
(cfg
  (any compile-profile test)
  (define compiler-load-profile-input-bytes-metric : i64
    350))

(cfg
  (any compile-profile test)
  (define (compiler-load-profile-note-input-bytes! [count : i64]) : unit
    ;; Standalone `check`, manifest, and test readers intentionally use the
    ;; compatibility session, whose interner may expose a narrower leaf metric
    ;; view. Only an installed driver-owned load session carries the full
    ;; CompilerProfileState address used by slot 350.
    (if (not (compiler-load-active-session-live?))
      unit
      (let
        [intern-state : ci.InternCompatState
          (compiler-load-session-state-interns
            (& compiler-load-active-session-state))]
        [metrics-address : u64
          (ci.intern-compat-state-profile-metrics-address-ref (& intern-state))]
        (if (= metrics-address (cast 0 : u64))
          unit
          (unsafe
            (let
              [slot : (MutPtr i64)
                (ptr-offset
                  (int->ptr metrics-address : (MutPtr i64))
                  compiler-load-profile-input-bytes-metric)]
              (ptr-write! slot (+ (ptr-read slot) count)))))))))

;; Sources, manifests, and include payloads are interpreted as text here.
;; Make that conversion explicit at the binary IO boundary.
(define (compiler-load-read-file-text [path : (& path str)]) : String
  (compiler-load-file-bytes-to-source (io.read-file (string.copy path))))

(define (compiler-load-file-bytes-to-source [contents : byte_buf.ByteBuf]) : String
  (let
    [count : i64 (byte_buf.len contents)]
    [_profile-input : unit
      (cfg compile-profile (compiler-load-profile-note-input-bytes! count) unit)]
    (if (= count 0)
      ""
      ;; `contents` is a fresh, unaliased read result and is never mutated or
      ;; exposed after this point. Transfer its active-arena backing storage
      ;; into the immutable String view instead of copying every source byte a
      ;; second time through the general-purpose `ByteBuf.to-string` boundary.
      (unsafe
        (string-from-bytes
          (byte_buf.bytes-data (byte_buf.as-bytes (& contents)))
          count)))))

(define (compiler-load-try-read-disk-text [path : (& source str)]) : io.ResultIoString
  (let
    [contents (try (io.try-read-file path))]
    (OkIoString (compiler-load-file-bytes-to-source contents))))

;; Only a confirmed absence permits fallback. Let the checked reader
;; diagnose a failed probe.
(define (compiler-load-source-absent? [path : (& path str)]) : bool
  (match (io.try-file-exists? path)
    [(OkIoBool exists) (not exists)]
    [(ErrIoBool _) false]))

(define (compiler-load-source-read-diagnostic [path : (& path str)]) : (Box
    cdiag.CompilerDiagnostic)
  (box
    (cdiag.compiler-diagnostic-load
      SourceRead
      (cdiag.compiler-diagnostic-at-start
        (string.copy path)
        (str_cat.str-cat
          "compiler-load: cannot read import "
          (string.copy path))))))

(define (compiler-load-lex-token-buffer-arena-handle) : i64
  (lexer.spanned-token-buffer-arena-handle-value))

(define (compiler-load-reader-node-pool-arena-handle) : i64
  (reader.sp-node-pool-base-arena-handle-value))

;; Retire the frontend token buffer once a whole-program load has returned its
;; `ast.AstDeclList`. It is pure scan scratch whose contents were already copied
;; out by value; see the no-dangling argument at its release site in `lex.tl`.
;; Only single-entry compile paths call this: a session that reuses loader
;; state across jobs would just pay the regrow.
;;
;; The spanned reader pool (`reader-node-pool`) is deliberately NOT released
;; here. It doubles as the declaration/member origin side table: the parser
;; compacts `__tl_decl_origin` and `__tl_member_origin` runs below each form's
;; mark, and `compiler_symbols.tl`, `compiler_semantic_index.tl`, and the
;; `tc-typecheck-diag-with-*path` error paths in `compiler_typecheck_core.tl`
;; scan those records long after load. Releasing it would silently downgrade
;; every origin lookup to `None`, so those records must live as long as the
;; declarations they describe.
(define (compiler-load-release-frontend-scan-arenas!) : unit
  (lexer.spanned-token-buffer-release!))

;; Whole-program uncached handoff: release pure scan storage and transfer the
;; compact declaration/member-origin prefix out of the reader arena
;; whose capacity was sized by the largest transient source form.  Source text,
;; token rows and reader builders are not part of this graph;
;; the stable row ids and by-value spans are the only data later diagnostics,
;; symbol collection, semantic indexing, and macro/typecheck paths consume.
(define (compiler-load-transfer-frontend-handoff!) : unit
  (compiler-load-release-frontend-scan-arenas!)
  (reader.sp-node-pool-compact-retained!))

(defenum ResultCompilerLoad
  (:must-use)
  (Ok ast.AstDeclList sym_i64_env.SymI64Env)
  (Err (Box cdiag.CompilerDiagnostic)))

(defenum ResultCompilerLoadWithPaths
  (:must-use)
  (Ok
    ast.AstDeclList
    ast.AstDeclPathList
    ast.AstDeclModuleList
    sym_i64_env.SymI64Env)
  (Err (Box cdiag.CompilerDiagnostic)))

(defenum CompilerLoadMaybePath
  (CompilerLoadNoPath)
  (CompilerLoadSomePath String))

(defenum CompilerLoadRootPath
  (RootAbsent)
  (RootFound String)
  (RootProbeFailed String))

;; The error carries the original spelling needed for a source diagnostic.
(defenum ResultCompilerLoadFilePath
  (:must-use)
  (Ok String)
  (Err String)
  (ManifestError (Box cdiag.CompilerDiagnostic)))

(defenum CompilerLoadMaybeString
  (CompilerLoadNoString)
  (CompilerLoadSomeString String))

(defenum ResultPkgResolve
  (:must-use)
  (Ok String)
  (Err String)
  (ManifestError (Box cdiag.CompilerDiagnostic)))

(defstruct CompilerLoadResolvedImport
  (resolved String)
  (kind ast.AstImportKind)
  ;; Canonical dotted identity of the file-backed module, without a selected
  ;; item or wildcard suffix.
  (module-name String)
  (expected-module ast.AstMaybeModuleName)
  (alias ast.AstMaybeImportAlias))

(defenum ResultCompilerLoadResolvedImport
  (:must-use)
  (Ok CompilerLoadResolvedImport)
  (Err String)
  (ManifestError (Box cdiag.CompilerDiagnostic)))

(defstruct CompilerLoadPackageEntry
  (entry-path String)
  (manifest-dir String)
  (owner String)
  (version String)
  (settings CompilerPkgSettings))

(defenum ResultCompilerLoadPackageEntry
  (:must-use)
  (Ok CompilerLoadPackageEntry)
  (Err (Box cdiag.CompilerDiagnostic)))

(defenum CompilerLoadPackageSpmdInterface
  (Unavailable)
  (Available String tlci.TlciSpmdCallables))

(defenum ResultCompilerLoadPackageSpmdInterface
  (:must-use)
  (Ok CompilerLoadPackageSpmdInterface)
  (Err String))

(defenum CompilerLoadMaybeModuleId
  (CompilerLoadNoModuleId)
  (CompilerLoadSomeModuleId String i64))

(defenum CompilerLoadMaybeDecl
  (CompilerLoadNoDecl)
  (CompilerLoadSomeDecl ast.AstDecl))

(defenum ResultCompilerLoadInclude
  (:must-use)
  (Ok ast.AstDecl)
  (Err (Box cdiag.CompilerDiagnostic)))

(defenum ResultCompilerLoadModuleId
  (:must-use)
  (Ok String i64)
  (Err (Box cdiag.CompilerDiagnostic)))

(defstruct CompilerLoadParseIdentity
  (source-path-id i64)
  (module-fallback-id i64)
  (decl-owner-id i64))

;; The module a loaded source falls back to when it declares none: its
;; stdlib.<module> identity under a configured stdlib root, else the caller's.
(defstruct CompilerLoadModuleFallback
  (module String)
  (module-id i64)
  (stdlib-source? bool))

(defenum ResultCompilerLoadAliasCheck
  (:must-use)
  (Ok)
  (Err (Box cdiag.CompilerDiagnostic)))

(defstruct CompilerLoadUnqualifiedImportState
  (source-ids load_i64_i64_map.Map)
  (source-modules load_i64_i64_map.Map)
  ;; Declaration index of each name a module declares itself. Only modules
  ;; with unqualified imports are recorded: no other module can collide.
  (local-decls load_i64_i64_map.Map))

(defstruct CompilerLoadUnqualifiedImportCollision
  (name String)
  (first-module String)
  (second-module String)
  (path String)
  (span ast.AstSourceSpan)
  ;; Declaration index of the importing module's own declaration of `name`,
  ;; or -1 when both bindings are imports.
  (local-index i64))

(defenum CompilerLoadUnqualifiedImportStep
  (Ok)
  (Collision CompilerLoadUnqualifiedImportCollision))

(defenum CompilerLoadSurfaceMaybeString
  (CompilerLoadSurfaceNoString)
  (CompilerLoadSurfaceSomeString String))

(defenum CompilerLoadSurfaceImportKind
  (CompilerLoadSurfaceImportModule)
  (CompilerLoadSurfaceImportMacro)
  (CompilerLoadSurfaceImportMacroDecls))

(defstruct CompilerLoadSurfaceImport
  (kind CompilerLoadSurfaceImportKind)
  ;; The lexical module that owns this import. Surface summaries can contain
  ;; nested module bodies, so the source path alone is not enough to recover
  ;; the definition environment of a retained macro body.
  (module i64)
  (source-path String)
  (import-path String)
  (module-name CompilerLoadSurfaceMaybeString)
  (alias CompilerLoadSurfaceMaybeString)
  (default-alias CompilerLoadSurfaceMaybeString)
  (span ast.AstSourceSpan))

(defstruct CompilerLoadSurfaceImportList
  ;; Surface builders count first and retain a right-sized array in source
  ;; order. `len` stays explicit so consumers never derive logical shape from
  ;; a boxed tail.
  (slots (__tl_dyn-array CompilerLoadSurfaceImport))
  (len i64))

(defenum CompilerLoadSurfaceMacroResultKind
  (CompilerLoadSurfaceMacroExpr)
  (CompilerLoadSurfaceMacroModule)
  (CompilerLoadSurfaceMacroDecls)
  (CompilerLoadSurfaceMacroOther))

;; A summary determines which structurally-observed uses make a lazy alias
;; materialize. Ordinary module surfaces need either an alias-qualified use or
;; a visible declaration name; a declaration-macro-only surface needs an
;; alias-qualified use, while all observable surfaces stay eager.
(defenum CompilerLoadLazyImportPolicy
  (CompilerLoadLazyImportEager)
  (CompilerLoadLazyImportQualified)
  (CompilerLoadLazyImportDirect))

;; This remains the loader's compact observation. In addition to its existing
;; policy bits, it carries the exact first member of each qualified use. Direct
;; or unresolved observations convert to conservative full structural demand.
(defstruct CompilerLoadLazyAliasDemand
  (qualified bool)
  (direct bool)
  (unknown bool)
  (members sym_i64_env.SymI64Env))

(defenum CompilerLoadSurfaceDeclKind
  (CompilerLoadSurfaceValue)
  (CompilerLoadSurfaceFunction)
  (CompilerLoadSurfaceExtern)
  (CompilerLoadSurfaceStruct)
  (CompilerLoadSurfaceEnum)
  (CompilerLoadSurfaceMacro)
  (CompilerLoadSurfaceDispatch)
  (CompilerLoadSurfaceTest)
  (CompilerLoadSurfaceIncludeStr)
  (CompilerLoadSurfaceIncludeStrComptime)
  (CompilerLoadSurfaceIncludeBin))

(defenum CompilerLoadSurfaceSignature
  (CompilerLoadSurfaceNoSignature)
  (CompilerLoadSurfaceValueSignature ast.AstMaybeType)
  (CompilerLoadSurfaceFunctionSignature ast.AstParamList ast.AstType)
  (CompilerLoadSurfaceExternSignature
    ast.AstExternKind
    ast.AstExternMetadata
    ast.AstType)
  (CompilerLoadSurfaceStructSignature
    ast.AstLifetimeList
    ast.AstStructRepr
    ast.AstStructCleanup
    i64
    ast.AstFieldDefList)
  (CompilerLoadSurfaceEnumSignature
    ast.AstLifetimeList
    ast.AstEnumCleanup
    i64
    ast.AstVariantDefList)
  (CompilerLoadSurfaceMacroSignature ast.AstMacroParamList ast.AstType i64)
  (CompilerLoadSurfaceDispatchSignature ast.AstDispatchVariantList))

(defstruct CompilerLoadSurfaceDecl
  (kind CompilerLoadSurfaceDeclKind)
  (name i64)
  (module i64)
  (signature CompilerLoadSurfaceSignature)
  (macro-result CompilerLoadSurfaceMacroResultKind)
  (has-cleanup bool)
  (has-export bool)
  (has-generated-meta bool)
  (was-unsafe bool)
  (span ast.AstSourceSpan))

(defstruct CompilerLoadSurfaceDeclList
  ;; Declarations are stored in source order, including declarations flattened
  ;; from nested module bodies.
  (slots (__tl_dyn-array CompilerLoadSurfaceDecl))
  (len i64))

(defstruct CompilerLoadSurfaceBuild
  (import-slots (__tl_dyn-array CompilerLoadSurfaceImport))
  (import-len i64)
  (decl-slots (__tl_dyn-array CompilerLoadSurfaceDecl))
  (decl-len i64)
  (has-tests bool)
  (has-export-metadata bool)
  (has-generated-decls bool)
  (has-decl-emitting-macro bool))

(defstruct CompilerLoadSurfaceCounts
  (imports i64)
  (decls i64))

(defstruct CompilerLoadSurfaceSummary
  ;; `module-id` is the load/dedup identity; aliases target the separate
  ;; `declaration-module-id` when a source declares an explicit module.
  (module-id i64)
  (declaration-module-id i64)
  (explicit-module bool)
  ;; True when this source was established through a module-qualified identity.
  (qualified-load bool)
  (source-path-id i64)
  (source-path String)
  (root-id String)
  (imports CompilerLoadSurfaceImportList)
  (decls CompilerLoadSurfaceDeclList)
  (has-tests bool)
  (has-export-metadata bool)
  (has-generated-decls bool)
  (has-decl-emitting-macro bool)
  (lazy-policy CompilerLoadLazyImportPolicy))

(defstruct CompilerLoadSurfaceSummaryList
  ;; Physical order is oldest-to-newest so recording is amortized O(1).
  ;; Accessors expose the previous logical newest-to-oldest order.
  (slots (__tl_dyn-array CompilerLoadSurfaceSummary))
  (len i64))

(define (compiler-load-surface-import-list-empty) : CompilerLoadSurfaceImportList
  (CompilerLoadSurfaceImportList
    (__tl_make-array CompilerLoadSurfaceImport 0)
    0))

(define (compiler-load-surface-import-list-count
  [imports : (& imports CompilerLoadSurfaceImportList)]) : i64
  imports.len)

(define (clone-compiler-load-surface-maybe-string
  [value : (& CompilerLoadSurfaceMaybeString)]) : CompilerLoadSurfaceMaybeString
  (match value
    [(CompilerLoadSurfaceNoString) CompilerLoadSurfaceNoString]
    [(CompilerLoadSurfaceSomeString text)
      (CompilerLoadSurfaceSomeString (string.copy text))]))

(define (clone-compiler-load-surface-import-kind
  [kind : (& CompilerLoadSurfaceImportKind)]) : CompilerLoadSurfaceImportKind
  (match kind
    [(CompilerLoadSurfaceImportModule) CompilerLoadSurfaceImportModule]
    [(CompilerLoadSurfaceImportMacro) CompilerLoadSurfaceImportMacro]
    [(CompilerLoadSurfaceImportMacroDecls) CompilerLoadSurfaceImportMacroDecls]))

(define (clone-compiler-load-surface-decl-kind
  [kind : (& CompilerLoadSurfaceDeclKind)]) : CompilerLoadSurfaceDeclKind
  (match kind
    [(CompilerLoadSurfaceValue) CompilerLoadSurfaceValue]
    [(CompilerLoadSurfaceFunction) CompilerLoadSurfaceFunction]
    [(CompilerLoadSurfaceExtern) CompilerLoadSurfaceExtern]
    [(CompilerLoadSurfaceStruct) CompilerLoadSurfaceStruct]
    [(CompilerLoadSurfaceEnum) CompilerLoadSurfaceEnum]
    [(CompilerLoadSurfaceMacro) CompilerLoadSurfaceMacro]
    [(CompilerLoadSurfaceDispatch) CompilerLoadSurfaceDispatch]
    [(CompilerLoadSurfaceTest) CompilerLoadSurfaceTest]
    [(CompilerLoadSurfaceIncludeStr) CompilerLoadSurfaceIncludeStr]
    [(CompilerLoadSurfaceIncludeStrComptime)
      CompilerLoadSurfaceIncludeStrComptime]
    [(CompilerLoadSurfaceIncludeBin) CompilerLoadSurfaceIncludeBin]))

(define (clone-compiler-load-surface-macro-result-kind
  [kind : (& CompilerLoadSurfaceMacroResultKind)]) : CompilerLoadSurfaceMacroResultKind
  (match kind
    [(CompilerLoadSurfaceMacroExpr) CompilerLoadSurfaceMacroExpr]
    [(CompilerLoadSurfaceMacroModule) CompilerLoadSurfaceMacroModule]
    [(CompilerLoadSurfaceMacroDecls) CompilerLoadSurfaceMacroDecls]
    [(CompilerLoadSurfaceMacroOther) CompilerLoadSurfaceMacroOther]))

(define (clone-compiler-load-lazy-import-policy
  [policy : (& CompilerLoadLazyImportPolicy)]) : CompilerLoadLazyImportPolicy
  (match policy
    [(CompilerLoadLazyImportEager) CompilerLoadLazyImportEager]
    [(CompilerLoadLazyImportQualified) CompilerLoadLazyImportQualified]
    [(CompilerLoadLazyImportDirect) CompilerLoadLazyImportDirect]))

(define (clone-compiler-load-surface-import
  [item : (& CompilerLoadSurfaceImport)]) : CompilerLoadSurfaceImport
  (CompilerLoadSurfaceImport
    (clone-compiler-load-surface-import-kind (& item.kind))
    item.module
    (string.copy (& item.source-path))
    (string.copy (& item.import-path))
    (clone-compiler-load-surface-maybe-string (& item.module-name))
    (clone-compiler-load-surface-maybe-string (& item.alias))
    (clone-compiler-load-surface-maybe-string (& item.default-alias))
    (ast.clone-ast-source-span (& item.span))))

(define (clone-compiler-load-surface-import-list
  [items : (& CompilerLoadSurfaceImportList)]) : CompilerLoadSurfaceImportList
  (let
    [count : i64 items.len]
    [slots : (__tl_dyn-array CompilerLoadSurfaceImport)
      (__tl_make-array CompilerLoadSurfaceImport count)]
    (for [index (iterator.range 0 count)]
      (set!
        (array-ref slots index)
        (clone-compiler-load-surface-import (& (array-ref items.slots index)))))
    (CompilerLoadSurfaceImportList slots count)))

(define (clone-compiler-load-surface-signature
  [sig : (& CompilerLoadSurfaceSignature)]) : CompilerLoadSurfaceSignature
  (match sig
    [(CompilerLoadSurfaceNoSignature) CompilerLoadSurfaceNoSignature]
    [(CompilerLoadSurfaceValueSignature maybe-ty)
      (CompilerLoadSurfaceValueSignature maybe-ty)]
    [(CompilerLoadSurfaceFunctionSignature params ret)
      (CompilerLoadSurfaceFunctionSignature
        (ast.clone-ast-param-list params)
        ret)]
    [(CompilerLoadSurfaceExternSignature kind meta ty)
      (CompilerLoadSurfaceExternSignature
        kind
        (ast.clone-ast-extern-metadata meta)
        ty)]
    [(CompilerLoadSurfaceStructSignature lifetimes repr cleanup markers fields)
      (CompilerLoadSurfaceStructSignature
        (ast.ast-lifetime-list-copy lifetimes)
        (ast.ast-struct-repr-copy repr)
        cleanup
        markers
        (ast.clone-ast-field-def-list fields))]
    [(CompilerLoadSurfaceEnumSignature lifetimes cleanup markers variants)
      (CompilerLoadSurfaceEnumSignature
        (ast.ast-lifetime-list-copy lifetimes)
        cleanup
        markers
        (ast.clone-ast-variant-def-list variants))]
    [(CompilerLoadSurfaceMacroSignature params ret body)
      (CompilerLoadSurfaceMacroSignature
        (ast.clone-ast-macro-param-list params)
        ret
        body)]
    [(CompilerLoadSurfaceDispatchSignature variants)
      (CompilerLoadSurfaceDispatchSignature
        (ast.clone-ast-dispatch-variant-list variants))]))

(define (clone-compiler-load-surface-decl [item : (& CompilerLoadSurfaceDecl)]) : CompilerLoadSurfaceDecl
  (CompilerLoadSurfaceDecl
    (clone-compiler-load-surface-decl-kind (& item.kind))
    item.name
    item.module
    (clone-compiler-load-surface-signature (& item.signature))
    (clone-compiler-load-surface-macro-result-kind (& item.macro-result))
    item.has-cleanup
    item.has-export
    item.has-generated-meta
    item.was-unsafe
    (ast.clone-ast-source-span (& item.span))))

(define (clone-compiler-load-surface-decl-list
  [items : (& CompilerLoadSurfaceDeclList)]) : CompilerLoadSurfaceDeclList
  (let
    [count : i64 items.len]
    [slots : (__tl_dyn-array CompilerLoadSurfaceDecl)
      (__tl_make-array CompilerLoadSurfaceDecl count)]
    (for [index (iterator.range 0 count)]
      (set!
        (array-ref slots index)
        (clone-compiler-load-surface-decl (& (array-ref items.slots index)))))
    (CompilerLoadSurfaceDeclList slots count)))

(define (clone-compiler-load-surface-summary
  [summary : (& CompilerLoadSurfaceSummary)]) : CompilerLoadSurfaceSummary
  (CompilerLoadSurfaceSummary
    summary.module-id
    summary.declaration-module-id
    summary.explicit-module
    summary.qualified-load
    summary.source-path-id
    (string.copy (& summary.source-path))
    (string.copy (& summary.root-id))
    (clone-compiler-load-surface-import-list (& summary.imports))
    (clone-compiler-load-surface-decl-list (& summary.decls))
    summary.has-tests
    summary.has-export-metadata
    summary.has-generated-decls
    summary.has-decl-emitting-macro
    (clone-compiler-load-lazy-import-policy (& summary.lazy-policy))))

(define (compiler-load-surface-import-list-at
  [imports : (& imports CompilerLoadSurfaceImportList)]
  [index : i64]) : CompilerLoadSurfaceImport
  (clone-compiler-load-surface-import (& (array-ref imports.slots index))))

(define (compiler-load-surface-decl-list-empty) : CompilerLoadSurfaceDeclList
  (CompilerLoadSurfaceDeclList (__tl_make-array CompilerLoadSurfaceDecl 0) 0))

(define (compiler-load-surface-decl-list-count
  [decls : (& decls CompilerLoadSurfaceDeclList)]) : i64
  decls.len)

(define (compiler-load-surface-decl-list-at
  [decls : (& decls CompilerLoadSurfaceDeclList)]
  [index : i64]) : CompilerLoadSurfaceDecl
  (clone-compiler-load-surface-decl (& (array-ref decls.slots index))))

;; Read-only searches borrow candidates; retained payloads use the owning accessor.
(define (compiler-load-surface-decl-list-borrow-at
  [decls : (& decls CompilerLoadSurfaceDeclList)]
  [index : i64]) : (& decls CompilerLoadSurfaceDecl)
  (& (array-ref decls.slots index)))

(define (compiler-load-surface-summary-list-empty) : CompilerLoadSurfaceSummaryList
  (CompilerLoadSurfaceSummaryList
    (__tl_make-array CompilerLoadSurfaceSummary 0)
    0))

(define (compiler-load-surface-summary-list-count
  [summaries : (& summaries CompilerLoadSurfaceSummaryList)]) : i64
  summaries.len)

(define (compiler-load-surface-summary-list-at
  [summaries : (& summaries CompilerLoadSurfaceSummaryList)]
  [index : i64]) : CompilerLoadSurfaceSummary
  (compiler-load-global-array-element-shared-view
    summaries.slots
    (- (- summaries.len index) 1)))

(defenum ResultCompilerLoadSurfaceSummary
  (:must-use)
  (Ok CompilerLoadSurfaceSummary)
  (Err (Box cdiag.CompilerDiagnostic)))

(defenum CompilerLoadMaybeSurfaceSummary
  (CompilerLoadNoSurfaceSummary)
  (CompilerLoadSomeSurfaceSummary CompilerLoadSurfaceSummary))

(defenum CompilerLoadPreludeCacheLookup
  (CompilerLoadPreludeCacheMiss)
  (CompilerLoadPreludeCacheHit
    ast.AstDeclList
    ast.AstDeclPathList
    ast.AstDeclModuleList
    sym_i64_env.SymI64Env))

(defstruct CompilerLoadInternIdSeq
  (slots (__tl_dyn-array i64))
  (len i64))

(defstruct CompilerLoadPreludeCacheKey
  (root-ids CompilerLoadInternIdSeq)
  (cfgs sym_i64_env.SymI64Env))

(defenum CompilerLoadPreludeCacheSlot
  (CompilerLoadPreludeCacheEmpty)
  (CompilerLoadPreludeCacheFull
    CompilerLoadPreludeCacheKey
    ast.AstDeclList
    ast.AstDeclPathList
    ast.AstDeclModuleList
    sym_i64_env.SymI64Env))

(defenum CompilerLoadProgramCacheLookup
  (CompilerLoadProgramCacheMiss)
  (CompilerLoadProgramCacheHit ast.AstProgram))

(defenum CompilerLoadProgramSourceKind
  (CompilerLoadProgramFile)
  (CompilerLoadProgramEmbedded))

(defstruct CompilerLoadProgramCacheKey
  (kind CompilerLoadProgramSourceKind)
  (path-id i64)
  (cfgs sym_i64_env.SymI64Env))

(defenum CompilerLoadProgramCacheSlot
  (CompilerLoadProgramCacheEmpty)
  (CompilerLoadProgramCacheFull CompilerLoadProgramCacheKey ast.AstProgram))

(defenum CompilerLoadProgramAdmissionSlot
  (CompilerLoadProgramAdmissionEmpty)
  (CompilerLoadProgramAdmissionFull CompilerLoadProgramCacheKey))

;; A program the top-level load in progress parsed (#10495). One load reaches
;; a shared source once per importer, and both walkers parse before their
;; seen-module check, so each source is parsed once per load and reused. The
;; program points into the load's node pools (named by their base arena, with
;; the pool length after the parse), so the table is emptied when the depth-0
;; frame exits and whenever the pools are reset. Typecheck rewrites parsed
;; nodes in place (dotted fields, bare variants, macro hygiene), so the
;; declarations of one parse reach at most one consumer that keeps them
;; (`claimed`); a consumer that finds the module already loaded only reads it.
(defenum CompilerLoadParsedProgramSlot
  (CompilerLoadParsedProgramEmpty)
  (CompilerLoadParsedProgram CompilerLoadProgramCacheKey i64 i64 ast.AstProgram))

(defstruct CompilerLoadParsedPrograms
  (slots (__tl_dyn-array CompilerLoadParsedProgramSlot))
  (claimed (__tl_dyn-array bool))
  ;; Source path id -> index of its latest slot.
  (by-path load_i64_i64_map.Map)
  (len i64))

(defenum CompilerLoadParsedProgramUse
  (CompilerLoadParsedProgramParse)
  (CompilerLoadParsedProgramReuse ast.AstProgram))

;; Who asks for a parsed program: a surface summary only reads it; a loading
;; frame (`loads`) keeps its declarations unless the module it names, from
;; `path` and the module fallback, is already in `seen`.
(defstruct CompilerLoadParsedProgramConsumer
  (loads bool)
  (path String)
  (seen sym_i64_env.SymI64Env)
  (module-fallback String)
  (module-fallback-id i64))

(define compiler-load-program-cache-capacity : i64
  256)
(define compiler-load-local-program-cache-node-limit : i64
  2048)
(define compiler-load-runtime-prelude-cache-capacity : i64
  16)
(define compiler-load-dotted-path-cache-capacity : i64
  256)

(defstruct CompilerLoadLazyQualifiedObserverFrame
  (active bool)
  (exhaustive bool)
  (root-id i64)
  (members sym_i64_env.SymI64Env)
  (secondary-root-id i64)
  (secondary-members sym_i64_env.SymI64Env)
  (secondary-qualified bool)
  (secondary-direct bool))

;; Strict-LIFO observer snapshots. The contiguous `slots[0 .. len)` prefix is
;; live and ordered oldest-to-newest; the newest frame is always `len - 1`.
;; Reset replaces this value instead of retaining capacity because traversal
;; slots may belong to the just-reclaimed entry arena.
(defstruct CompilerLoadLazyQualifiedObserverStack
  (slots (__tl_dyn-array CompilerLoadLazyQualifiedObserverFrame))
  (len i64))

(defstruct CompilerLoadLazyQualifiedObserverState
  ;; flags: active, exhaustive, secondary-qualified, secondary-direct.
  (flags (__tl_dyn-array bool))
  ;; root-ids/member-sets: primary, secondary.
  (root-ids (__tl_dyn-array i64))
  (member-sets (__tl_dyn-array sym_i64_env.SymI64Env))
  (stack (__tl_dyn-array CompilerLoadLazyQualifiedObserverStack)))

;; One stdlib module's proof that its disk text matched its embedded copy
;; (#8765), kept as the spans the payload dropped from that text: with the
;; payload they determine the text exactly, so a later read equal to it matches
;; too, from any root, and a read that differs anywhere is proved afresh. A
;; mismatch is not kept.
(defstruct CompilerLoadStdlibProof
  (suffix String)
  (dropped ces.CompilerEmbeddedStdlibDroppedSpans))

;; Proofs a batch keeps across its entries, one per suffix, in `arena`, which
;; outlives the per-entry provenance reset. `arena` is 0 unless the batch
;; driver enabled retention: a single compile has no later entry to serve and
;; retains nothing.
(defstruct CompilerLoadStdlibProofs
  (slots (__tl_dyn-array CompilerLoadStdlibProof))
  (len i64)
  (arena i64))

;; Embedded-stdlib route trust belongs to the load session whose intern table
;; produced these ids. Keeping the map heads in the session prevents a batch
;; reset or an interleaved job from reinterpreting a numeric id under another
;; intern generation.
(defstruct CompilerLoadPreludeFailure
  (suffix-id i64)
  (primary? bool))

(defstruct CompilerLoadEmbeddedStdlibProvenanceState
  (module-ids (__tl_dyn-array sym_i64_env.SymI64Env))
  (embedded-source-paths (__tl_dyn-array sym_i64_env.SymI64Env))
  (equivalence-cache (__tl_dyn-array sym_i64_env.SymI64Env))
  ;; Physical source path -> stdlib suffix, for each stdlib module read from a
  ;; path not already spelled `stdlib/<suffix>` (#8430). The module's name
  ;; identity is `stdlib/<suffix>` wherever its root lies relative to the cwd;
  ;; its path stays physical. -1 marks a path whose suffix another file also
  ;; claimed.
  (canonical-paths (__tl_dyn-array sym_i64_env.SymI64Env))
  ;; Stdlib suffix -> the first physical path noted for it.
  (suffix-claims (__tl_dyn-array sym_i64_env.SymI64Env))
  ;; Each explicitly configured stdlib root (`--stdlib-root` /
  ;; `TYPELISP_STDLIB_ROOT`). A source anywhere under one has the stdlib
  ;; provider (#8733, #11186). Unconfigured local `stdlib/` directories are
  ;; never promoted here: verified embedded-equivalent disk files authenticate
  ;; only their own parsed declarations via `<embedded-stdlib>:` provenance.
  ;; Kept as text: interning a checkout path would put it into the embedded
  ;; image. The cell holds `compiler-load-no-stdlib-roots` until a root is
  ;; noted, so a reset allocates nothing that an arena reset could leave
  ;; dangling.
  (roots (__tl_dyn-array (__tl_dyn-array String)))
  ;; Each normalized `stdlib/...` path the resolver settled on the embedded
  ;; stdlib, and each it settled on a disk file of that spelling. The
  ;; spelling is also a cwd-relative path, so the loader reads a module from
  ;; the source its resolver chose instead of probing the disk (#10843). Held
  ;; as text like ROOTS, starting as `compiler-load-no-stdlib-roots`.
  (resolved-embedded (__tl_dyn-array (__tl_dyn-array String)))
  (resolved-disk (__tl_dyn-array (__tl_dyn-array String)))
  ;; The local stdlib tree of the load, set by the entry that starts it: empty
  ;; until then, else one directory ("" is the cwd). Every stdlib resolution
  ;; of the load, ordinary, package, generated or relative, uses it.
  (local-tree (__tl_dyn-array (__tl_dyn-array String)))
  ;; Interned `<tli-stdlib>:...` provenance IDs hydrated from a prebuilt
  ;; stdlib `.tli` in this session (#8733). Distinct from disk paths under a
  ;; cwd `stdlib/`, and reset when the TLI catalog releases or provenance resets.
  (tli-stdlib-provenance-ids (__tl_dyn-array sym_i64_env.SymI64Env))
  (noted (__tl_dyn-array bool))
  ;; The configured prelude that failed directly or while loading an import.
  (prelude-failure (__tl_dyn-array CompilerLoadPreludeFailure))
  ;; Not cleared by the per-entry reset; see CompilerLoadStdlibProofs.
  (retained-proofs (__tl_dyn-array CompilerLoadStdlibProofs)))

;; A dependency catalog is admitted once for the load job and then selected by
;; the defining declaration's physical source provenance. The stable key keeps
;; reuse conservative across package builds, source edits, artifact rewrites,
;; hosts, callback ABIs, and producer compilers.
(defstruct CompilerLoadDependencyCatalogKey
  (canonical-root String)
  (package-name String)
  (package-version String)
  (artifact-path String)
  (source-digest i64)
  (image-content-hash i64)
  (host-platform i64)
  (callback-abi-version i64)
  (compiler-identity String))

(defenum CompilerLoadDependencyCatalogFailure
  (Missing String)
  (StaleSource i64 i64)
  (PackageMismatch String String String String)
  (WrongPlatform i64 i64)
  (Unsupported String)
  (Malformed String)
  (MappingFailure String))

(defenum CompilerLoadDependencyCatalogImage
  (None)
  (Some tlci.TlciImage))

(defenum CompilerLoadDependencyCatalogStatus
  (Unavailable CompilerLoadDependencyCatalogFailure)
  (TrustedMetadataOnly)
  (TrustedCode tlci_loader_support.TlciLoadedImage))

(defstruct CompilerLoadDependencyCatalogEntry
  (key CompilerLoadDependencyCatalogKey)
  (image CompilerLoadDependencyCatalogImage)
  ;; Metadata parser strings are reader-session views. Admission deep-copies
  ;; the SPMD interface into the registry owner before that session retires.
  (spmd-callables tlci.TlciSpmdCallables)
  (catalog-sha256 (Array u8 32))
  (status CompilerLoadDependencyCatalogStatus))

(defstruct CompilerLoadDependencyCatalogList
  (slots (__tl_dyn-array CompilerLoadDependencyCatalogEntry))
  (len i64))

(defstruct CompilerLoadDependencyCatalogRegistry
  ;; The registry owns parsed image/key storage. Native mappings must be
  ;; released before this arena is destroyed.
  (owner-arena (__tl_dyn-array i64))
  (entries (__tl_dyn-array CompilerLoadDependencyCatalogList))
  (generation (__tl_dyn-array i64))
  ;; The first failed release of a replaced mapping, copied into the owner
  ;; arena; empty when none failed. Session release reports it once.
  (deferred-release-error (__tl_dyn-array String)))

;; Small lifetime-bound capability used by typechecking after dependency
;; discovery is complete. The address points at the registry's stable one-slot
;; `entries` and `generation` cells; it avoids embedding the much wider
;; load-session value in the hot macro-walk record while retaining the session
;; ownership boundary.
(defstruct CompilerLoadDependencyCatalogHandle
  (entries-address i64)
  (generation-address i64))

;; A resolved entry is meaningful only inside the exact registry generation
;; and stable package image that produced it. Keep that complete capability
;; together until dispatch; the registry-owned APIs below revalidate every
;; component before reading the mapping.
(defstruct CompilerLoadDependencyCatalogCapability
  (handle CompilerLoadDependencyCatalogHandle)
  (slot i64)
  (key CompilerLoadDependencyCatalogKey)
  (registry-generation i64)
  ;; Diagnostic spellings use the compiler job's intern owner rather than the
  ;; catalog arena, so stale/released capabilities can fail without reading a
  ;; key whose mapping owner has already been retired.
  (package-name-id i64)
  (package-version-id i64)
  (artifact-path-id i64)
  (catalog-sha256 (Array u8 32))
  (resolved tlci_loader_support.TlciResolvedMacroEntry))

(defenum CompilerLoadDependencyCatalogLookup
  (NoCatalog)
  (MetadataOnly)
  (Resolved CompilerLoadDependencyCatalogCapability)
  (Shell CompilerLoadDependencyCatalogCapability)
  (Missing)
  (Unavailable CompilerLoadDependencyCatalogFailure))

(defenum CompilerLoadDependencyCatalogAdmittedImage
  (NoCatalog)
  (Unavailable CompilerLoadDependencyCatalogFailure)
  (TrustedMetadataOnly tlci.TlciImage)
  (TrustedCode tlci.TlciImage tlci_loader_support.TlciLoadedImage))

;; Stable verification summary for a job-owned dependency catalog and multi-
;; bundle TLI session.
(defstruct CompilerLoadDependencyCatalogObservation
  (entries i64)
  (generation i64)
  (unavailable i64)
  (metadata-only i64)
  (trusted-code i64)
  (code-bytes i64)
  (fixup-bytes i64)
  (entry-bytes i64)
  (import-bytes i64)
  (tli-active bool)
  (tli-package-bundles i64)
  (tli-hydrated-package-bundles i64)
  (tli-hydrated-modules i64)
  (tli-package-hits i64)
  (tli-force-source bool))

(defenum ResultCompilerLoadDependencyCatalogUnit
  (:must-use)
  (Ok)
  (Err String))

(define compiler-load-dependency-catalog-empty-slots : (__tl_dyn-array
    CompilerLoadDependencyCatalogEntry)
  (__tl_make-array CompilerLoadDependencyCatalogEntry 0))

(define (compiler-load-dependency-catalog-empty-list) : CompilerLoadDependencyCatalogList
  (CompilerLoadDependencyCatalogList
    (compiler-load-global-shared-view
      compiler-load-dependency-catalog-empty-slots)
    0))

(define (compiler-load-dependency-catalog-registry-new) : CompilerLoadDependencyCatalogRegistry
  (CompilerLoadDependencyCatalogRegistry
    (__tl_make-array 0)
    (__tl_make-array (compiler-load-dependency-catalog-empty-list))
    (__tl_make-array 0)
    (__tl_make-array "")))

;; What answers a session's source reads during an overlay check (#7455). While
;; `active`, an admitted overlay entry answers its canonical path, every other
;; source is read as usual, and each consumed source is recorded in `ledger`,
;; which allocates in `owner-arena` so it outlives per-file scratch arenas.
(defstruct CompilerLoadSourceProvider
  (active bool)
  (overlay source_overlay.CompilerSourceOverlay)
  (ledger source_overlay.CompilerSourceLedger)
  (owner-arena i64))

;; Job-scoped multi-bundle TLI catalog (sysroot stdlib.tli + transitive package
;; dependency .tli bundles) and hydrated semantic sidecar. Each bundle owns its
;; own arena so `compiler-load-session-state-tli-release!` destroys every byte
;; deterministically at job end or reset.
(defstruct CompilerLoadTliCatalogBox
  (multi tli_hydrate.TliMultiCatalog)
  (facts tli_hydrate.TliHydratedFacts)
  (source-stdlib-needed svec.Vec)
  (package-tli-hits i64))

(defenum ResultCompilerLoadPackageTliHydrate
  (:must-use)
  (Ok
    ast.AstDeclList
    ast.AstDeclPathList
    ast.AstDeclModuleList
    sym_i64_env.SymI64Env
    i64)
  (Missing)
  (Err (Box cdiag.CompilerDiagnostic)))

(defenum ResultCompilerLoadPackageDepImport
  (:must-use)
  (Ok
    ast.AstDeclList
    ast.AstDeclPathList
    ast.AstDeclModuleList
    sym_i64_env.SymI64Env
    i64)
  (Err (Box cdiag.CompilerDiagnostic)))

(define (compiler-load-tli-ptr-cell) : (__tl_dyn-array i64)
  (__tl_make-array i64 6))

;; Loader cache and traversal data is owned by an explicit session state. The
;; no-argument compatibility helpers below are serial/test-only adapters over
;; the active state pointer. State-owned driver reset paths use the explicit
;; APIs so resetting one job cannot mutate another job's storage.
;; These graph-wide inputs are copied into the existing TLI catalog arena.
;; Keep spellings rather than intern IDs across package parsing boundaries.
(defenum CompilerLoadPackageGraphInputs
  (Absent)
  (Present
    target_cfg.CompilerTargetCfg
    cfg_core.CompilerCfgSnapshot
    svec.Vec
    bool))

(defstruct CompilerLoadPackageSourceOptions
  (cfgs sym_i64_env.SymI64Env)
  (stdlib-roots svec.Vec))

(defstruct CompilerLoadSessionState
  (cache-enabled (__tl_dyn-array bool))
  (program-cache-enabled (__tl_dyn-array bool))
  (ast-floor (__tl_dyn-array i64))
  (ty-floor (__tl_dyn-array i64))
  (intern-floor (__tl_dyn-array i64))
  (program-cache (__tl_dyn-array CompilerLoadProgramCacheSlot))
  (program-admission (__tl_dyn-array CompilerLoadProgramAdmissionSlot))
  (program-cache-ready (__tl_dyn-array bool))
  (program-admission-ready (__tl_dyn-array bool))
  (program-cache-hit-count (__tl_dyn-array i64))
  (program-cache-miss-count (__tl_dyn-array i64))
  (program-cache-store-count (__tl_dyn-array i64))
  (runtime-prelude-cache (__tl_dyn-array CompilerLoadPreludeCacheSlot))
  (runtime-prelude-cache-ready (__tl_dyn-array bool))
  (dotted-path-cache-ready (__tl_dyn-array bool))
  (dotted-path-cache-keys (__tl_dyn-array i64))
  (dotted-path-cache-values (__tl_dyn-array String))
  (dotted-path-cache-generation (__tl_dyn-array i64))
  (surface-summaries (__tl_dyn-array CompilerLoadSurfaceSummaryList))
  (surface-summary-load-depth (__tl_dyn-array i64))
  (lazy-import-skip-record-count (__tl_dyn-array i64))
  (lazy-qualified-observer CompilerLoadLazyQualifiedObserverState)
  (embedded-stdlib-provenance CompilerLoadEmbeddedStdlibProvenanceState)
  (dependency-catalog CompilerLoadDependencyCatalogRegistry)
  ;; Verification policy is snapshotted per package build before admission.
  ;; A process environment lookup must never become mutable route state shared
  ;; by interleaved compiler jobs.
  (dependency-tlci-force-source (__tl_dyn-array bool))
  (package-release (__tl_dyn-array bool))
  (invocation-paths cli_option.CompilerInvocationPaths)
  (manifests (__tl_dyn-array CompilerPackageManifestInput))
  ;; Intern table this session's floor bookkeeping is bound to once
  ;; `compiler-load-session-state-use-with-intern-state!` installs it; the
  ;; ready flag keeps legacy sessions on the compatibility-global floor path.
  (intern-state (__tl_dyn-array ci.InternCompatState))
  (intern-state-ready (__tl_dyn-array bool))
  ;; Standalone tools own the compatibility default session and may retire all
  ;; of its process-global state before compiling. Driver-owned sessions must
  ;; instead keep every id-keyed cache valid until the driver retires them.
  (standalone-reset-safe (__tl_dyn-array bool))
  ;; Surface summaries must outlive macro scratch, but no summary payload may
  ;; accumulate in the process-lived session owner across batch entries. The
  ;; mutable handle names a dedicated, resettable payload arena.
  (surface-summary-owner-arena (__tl_dyn-array i64))
  ;; Stable arena address of the canonical shallow state record. Every field
  ;; is itself an arena-backed handle, so reading this record preserves the
  ;; session identity without a reference-typed temporary during bootstrap.
  (owner-arena i64)
  (shared-address u64)
  (dotted-path-cache-owner-arena (__tl_dyn-array i64))
  (embedded-provenance-owner-arena (__tl_dyn-array i64))
  (source-provider (__tl_dyn-array CompilerLoadSourceProvider))
  (tli-catalog-ptr (__tl_dyn-array i64))
  (package-graph-inputs (__tl_dyn-array CompilerLoadPackageGraphInputs))
  ;; Independent failures of the top-level load in progress, in traversal
  ;; order: recovered parse diagnostics and unknown-import diagnostics. The
  ;; depth-0 frame empties it and fails with the last one (or its fatal error,
  ;; appended).
  (partial-diagnostics (__tl_dyn-array cdiag.CompilerDiagnosticList))
  ;; The deduplicated list of the last depth-0 load that failed that way, kept
  ;; for `compiler-load-session-take-load-diagnostics`.
  (load-diagnostics (__tl_dyn-array cdiag.CompilerDiagnosticList))
  ;; Programs parsed by the top-level load in progress; see
  ;; CompilerLoadParsedProgramSlot. Slot storage lives in `owner-arena`.
  (parsed-programs (__tl_dyn-array CompilerLoadParsedPrograms)))

;; Per-source traversal data stays explicit without widening the hot recursive
;; declaration-loader call for each independently owned field.
(defstruct CompilerLoadTraversalContext
  (load-state CompilerLoadSessionState)
  (importer-path-id i64)
  (importer-decl-owner-id i64)
  (importer-scan-decls ast.AstDeclList))

(define (compiler-load-session-state-bool-cell [value : bool]) : (__tl_dyn-array
    bool)
  (__tl_make-array value))

(define (compiler-load-session-state-flags-new) : (__tl_dyn-array bool)
  ;; Slot 0 is cache-enabled; slot 1 records embedded-stdlib source use; slot 2
  ;; enables lazy imports. Keep the flags in one allocation so the published
  ;; seed backend does not cross its per-function aggregate-allocation label
  ;; limit here.
  (let
    [flags : (__tl_dyn-array bool) (__tl_make-array bool 3)]
    (set! (array-ref flags 2) true)
    flags))

(define (compiler-load-session-state-i64-cell [value : i64]) : (__tl_dyn-array
    i64)
  (__tl_make-array value))

(define (compiler-load-lazy-qualified-observer-stack-empty) : CompilerLoadLazyQualifiedObserverStack
  (CompilerLoadLazyQualifiedObserverStack
    (__tl_make-array CompilerLoadLazyQualifiedObserverFrame 0)
    0))

(define (compiler-load-lazy-qualified-observer-state-new) : CompilerLoadLazyQualifiedObserverState
  (let
    [flags : (__tl_dyn-array bool) (__tl_make-array bool 4)]
    [root-ids : (__tl_dyn-array i64) (__tl_make-array i64 2)]
    [member-sets : (__tl_dyn-array sym_i64_env.SymI64Env)
      (__tl_make-array sym_i64_env.SymI64Env 2)]
    [stack : (__tl_dyn-array CompilerLoadLazyQualifiedObserverStack)
      (__tl_make-array (compiler-load-lazy-qualified-observer-stack-empty))]
    (set! (array-ref member-sets 0) (sym_i64_env.sym-i64-empty))
    (set! (array-ref member-sets 1) (sym_i64_env.sym-i64-empty))
    (CompilerLoadLazyQualifiedObserverState flags root-ids member-sets stack)))

(define (compiler-load-session-state-bool-cell-get
  [cell : (& cell (__tl_dyn-array bool))]) : bool
  (array-ref cell 0))

(define (compiler-load-session-state-bool-cell-set!
  [cell : (__tl_dyn-array bool)]
  [value : bool]) : unit
  (set! (array-ref cell 0) value))

(define compiler-load-no-stdlib-roots-cell : (__tl_dyn-array String)
  (__tl_make-array String 0))

;: The process-lived empty stdlib root list.
(define (compiler-load-no-stdlib-roots) : (__tl_dyn-array String)
  (unsafe
    (ptr-read (ptr-addr-of compiler-load-no-stdlib-roots-cell))))

(define (compiler-load-embedded-stdlib-provenance-state-new) : CompilerLoadEmbeddedStdlibProvenanceState
  (CompilerLoadEmbeddedStdlibProvenanceState
    (__tl_make-array (sym_i64_env.sym-i64-empty))
    (__tl_make-array (sym_i64_env.sym-i64-empty))
    (__tl_make-array (sym_i64_env.sym-i64-empty))
    (__tl_make-array (sym_i64_env.sym-i64-empty))
    (__tl_make-array (sym_i64_env.sym-i64-empty))
    (__tl_make-array (compiler-load-no-stdlib-roots))
    (__tl_make-array (compiler-load-no-stdlib-roots))
    (__tl_make-array (compiler-load-no-stdlib-roots))
    (__tl_make-array (compiler-load-no-stdlib-roots))
    (__tl_make-array (sym_i64_env.sym-i64-empty))
    (compiler-load-session-state-bool-cell false)
    (__tl_make-array (CompilerLoadPreludeFailure -1 false))
    (__tl_make-array
      (CompilerLoadStdlibProofs (__tl_make-array CompilerLoadStdlibProof 0) 0 0))))

(define (compiler-load-source-provider-inactive) : CompilerLoadSourceProvider
  (CompilerLoadSourceProvider
    false
    (source_overlay.compiler-source-overlay-empty "")
    (source_overlay.compiler-source-ledger-new
      (source_overlay.compiler-source-overlay-default-limits))
    0))

(define (compiler-load-source-provider-cell) : (__tl_dyn-array
    CompilerLoadSourceProvider)
  (__tl_make-array (compiler-load-source-provider-inactive)))

(define (compiler-load-session-package-profile
  [state : (& CompilerLoadSessionState)]) : pkg_profile.PackageProfile
  (if (array-ref state.package-release 0)
    (pkg_profile.PackageProfile.Release)
    (pkg_profile.PackageProfile.Dev)))

(define (compiler-load-session-set-package-profile!
  [state : CompilerLoadSessionState]
  [profile : pkg_profile.PackageProfile]) : unit
  (compiler-load-session-state-bool-cell-set!
    state.package-release
    (pkg_profile.package-profile-release? (& profile))))

(define (compiler-load-session-state-new-with-reset-safety-and-catalog
  [standalone-reset-safe : bool]
  [catalog : CompilerLoadDependencyCatalogRegistry]
  [profile : pkg_profile.PackageProfile]
  [invocation-paths : cli_option.CompilerInvocationPaths]
  [manifests : (__tl_dyn-array CompilerPackageManifestInput)]) : CompilerLoadSessionState
  (let
    [surface-summaries : (__tl_dyn-array CompilerLoadSurfaceSummaryList)
      (__tl_make-array (compiler-load-surface-summary-list-empty))]
    [surface-summary-load-depth : (__tl_dyn-array i64)
      (compiler-load-session-state-i64-cell 0)]
    [lazy-import-skip-record-count : (__tl_dyn-array i64)
      (compiler-load-session-state-i64-cell 0)]
    [lazy-qualified-observer : CompilerLoadLazyQualifiedObserverState
      (compiler-load-lazy-qualified-observer-state-new)]
    [initial : CompilerLoadSessionState
      (CompilerLoadSessionState
        (compiler-load-session-state-flags-new)
        (compiler-load-session-state-bool-cell true)
        (compiler-load-session-state-i64-cell 0)
        (compiler-load-session-state-i64-cell 0)
        (compiler-load-session-state-i64-cell 0)
        (__tl_make-array CompilerLoadProgramCacheSlot 256)
        (__tl_make-array CompilerLoadProgramAdmissionSlot 256)
        (compiler-load-session-state-bool-cell false)
        (compiler-load-session-state-bool-cell false)
        (compiler-load-session-state-i64-cell 0)
        (compiler-load-session-state-i64-cell 0)
        (compiler-load-session-state-i64-cell 0)
        (__tl_make-array CompilerLoadPreludeCacheSlot 16)
        (compiler-load-session-state-bool-cell false)
        (__tl_make-array bool compiler-load-dotted-path-cache-capacity)
        (__tl_make-array i64 compiler-load-dotted-path-cache-capacity)
        (__tl_make-array String compiler-load-dotted-path-cache-capacity)
        (compiler-load-session-state-i64-cell 0)
        surface-summaries
        surface-summary-load-depth
        lazy-import-skip-record-count
        lazy-qualified-observer
        (compiler-load-embedded-stdlib-provenance-state-new)
        catalog
        (compiler-load-session-state-bool-cell false)
        (compiler-load-session-state-bool-cell
          (pkg_profile.package-profile-release? (& profile)))
        invocation-paths
        manifests
        (__tl_make-array ci.InternCompatState 1)
        (compiler-load-session-state-bool-cell false)
        (compiler-load-session-state-bool-cell standalone-reset-safe)
        (compiler-load-session-state-i64-cell 0)
        (arena.tl_arena_current)
        0
        (compiler-load-session-state-i64-cell 0)
        (compiler-load-session-state-i64-cell 0)
        (compiler-load-source-provider-cell)
        (compiler-load-tli-ptr-cell)
        (__tl_make-array CompilerLoadPackageGraphInputs.Absent)
        (__tl_make-array (cdiag.compiler-diagnostic-list-empty))
        (__tl_make-array (cdiag.compiler-diagnostic-list-empty))
        (__tl_make-array (compiler-load-parsed-programs-empty)))]
    [cell : (__tl_dyn-array CompilerLoadSessionState) (__tl_make-array initial)]
    [address : u64
      (unsafe
        (ptr->int (__tl_array-data cell)))]
    [canonical : CompilerLoadSessionState
      (compiler-load-global-array-element-shared-view cell 0)]
    (set! canonical.shared-address address)
    (set! (array-ref cell 0) canonical)
    (compiler-load-global-array-element-shared-view cell 0)))

(define (compiler-load-session-state-new-with-standalone-reset-safety
  [standalone-reset-safe : bool]) : CompilerLoadSessionState
  (compiler-load-session-state-new-with-reset-safety-and-catalog
    standalone-reset-safe
    (compiler-load-dependency-catalog-registry-new)
    (pkg_profile.package-default-profile)
    (cli_option.compiler-invocation-paths)
    (__tl_make-array CompilerPackageManifestInput 0)))

(define (compiler-load-session-state-new-with-paths
  [standalone : bool]
  [paths : (& cli_option.CompilerInvocationPaths)]) : CompilerLoadSessionState
  (compiler-load-session-state-new-with-reset-safety-and-catalog
    standalone
    (compiler-load-dependency-catalog-registry-new)
    (pkg_profile.package-default-profile)
    (cli_option.clone-compiler-invocation-paths paths)
    (__tl_make-array CompilerPackageManifestInput 0)))

;; Serial CLI helpers reset to the default session between input files. Keep
;; both selectors inside the invocation, then restore their previous owners.
(defstruct CompilerCommandSession
  (active CompilerLoadSessionState)
  (previous-default CompilerLoadSessionState))

(define (compiler-command-session-enter
  [paths : (& cli_option.CompilerInvocationPaths)]) : CompilerCommandSession
  (compiler-command-session-enter-with-manifests
    paths
    (__tl_make-array CompilerPackageManifestInput 0)))

(define (compiler-command-session-enter-with-manifests
  [paths : (& cli_option.CompilerInvocationPaths)]
  [manifests : (__tl_dyn-array CompilerPackageManifestInput)]) : CompilerCommandSession
  (let
    [active : CompilerLoadSessionState
      (compiler-load-serial-test-session-state)]
    [_default-installed : unit (compiler-load-default-session-use!)]
    [previous-default : CompilerLoadSessionState
      (compiler-load-serial-test-session-state)]
    (compiler-load-default-session-state-set!
      (compiler-load-session-state-new-with-reset-safety-and-catalog
        true
        (compiler-load-dependency-catalog-registry-new)
        (pkg_profile.package-default-profile)
        (cli_option.clone-compiler-invocation-paths paths)
        manifests))
    (compiler-load-default-session-use!)
    (CompilerCommandSession active previous-default)))

(define (compiler-command-session-finish
  [previous : CompilerCommandSession]
  [status : i64]) : i64
  (compiler-load-default-session-use!)
  (compiler-load-tli-release!)
  (let
    [child : CompilerLoadSessionState (compiler-load-serial-test-session-state)]
    [released
      (compiler-load-session-state-dependency-catalog-release!
        (compiler-load-serial-test-session-state))]
    (compiler-load-session-state-surface-summaries-reset! (& child))
    (compiler-load-session-state-embedded-provenance-reset! (& child))
    (compiler-load-session-state-dotted-path-cache-reset! child)
    (compiler-load-default-session-state-set! previous.previous-default)
    (compiler-load-session-state-restore! previous.active)
    (match released
      [(Ok) status]
      [(Err message)
        (io.print-error message)
        1])))

(define (compiler-load-clone-manifest-inputs
  [source : (& (__tl_dyn-array CompilerPackageManifestInput))]) : (__tl_dyn-array
    CompilerPackageManifestInput)
  (let
    [inputs : (__tl_dyn-array CompilerPackageManifestInput)
      (__tl_make-array CompilerPackageManifestInput (array-length source))]
    (for [i (iterator.range 0 (array-length inputs))]
      (set!
        (array-ref inputs i)
        (clone-compiler-package-manifest-input (& (array-ref source i)))))
    inputs))

(define (compiler-load-session-state-new-for-invocation
  [parent : (& CompilerLoadSessionState)]) : CompilerLoadSessionState
  (compiler-load-session-state-new-with-reset-safety-and-catalog
    true
    (compiler-load-dependency-catalog-registry-new)
    (compiler-load-session-package-profile parent)
    (cli_option.clone-compiler-invocation-paths (& parent.invocation-paths))
    (compiler-load-clone-manifest-inputs (& parent.manifests))))

;; A package child owns fresh parse caches and hydrated surfaces, but borrows the
;; enclosing package's admitted images. Its teardown must release only those
;; derived surfaces, never the enclosing catalog or its executable mappings.
(define (compiler-load-session-state-new-for-package-child
  [parent : (& CompilerLoadSessionState)]
  [paths : (& cli_option.CompilerInvocationPaths)]) : CompilerLoadSessionState
  (let
    ;; Read before the catalog moves out of `parent`.
    [force-source : bool
      (compiler-load-session-state-dependency-tlci-force-source? (& parent))]
    [profile : pkg_profile.PackageProfile
      (compiler-load-session-package-profile parent)]
    [state : CompilerLoadSessionState
      (compiler-load-session-state-new-with-reset-safety-and-catalog
        true
        (owned_view.compiler-owned-reference-shared-view
          (& parent.dependency-catalog))
        profile
        (cli_option.clone-compiler-invocation-paths paths)
        (compiler-load-clone-manifest-inputs (& parent.manifests)))]
    (compiler-load-session-state-set-dependency-tlci-force-source!
      (owned_view.compiler-owned-shared-view state)
      force-source)
    state))

(define (compiler-load-session-state-new) : CompilerLoadSessionState
  (compiler-load-session-state-new-with-standalone-reset-safety false))

(define (compiler-load-session-state-tli-active?
  [state : (& CompilerLoadSessionState)]) : bool
  (!= (array-ref state.tli-catalog-ptr 0) 0))

(define (compiler-load-session-state-tli-arena
  [state : (& CompilerLoadSessionState)]) : i64
  (let
    [addr : i64 (array-ref state.tli-catalog-ptr 0)]
    (if (= addr 0)
      0
      (unsafe
        (deref (int->ptr (cast addr : u64) : (Ptr CompilerLoadTliCatalogBox))).multi.root-arena))))

(define (compiler-load-session-state-tli-arenas
  [state : (& CompilerLoadSessionState)]) : (__tl_dyn-array i64)
  (let
    [addr : i64 (array-ref state.tli-catalog-ptr 0)]
    (if (= addr 0)
      (__tl_make-array i64 0)
      (unsafe
        (let
          [holder : CompilerLoadTliCatalogBox
            (ptr-read
              (int->ptr (cast addr : u64) : (Ptr CompilerLoadTliCatalogBox)))]
          (tli_hydrate.tli-multi-catalog-arenas (& holder.multi)))))))

(define (compiler-load-session-state-tli-release!
  [state : (& CompilerLoadSessionState)]) : unit
  (owned_view.compiler-owned-cell-set!
    state.embedded-stdlib-provenance.tli-stdlib-provenance-ids
    0
    (sym_i64_env.sym-i64-empty))
  (owned_view.compiler-owned-cell-set!
    state.package-graph-inputs
    0
    CompilerLoadPackageGraphInputs.Absent)
  (let
    [addr : i64 (array-ref state.tli-catalog-ptr 0)]
    (when
      (!= addr 0)
      (unsafe
        (let
          [holder : CompilerLoadTliCatalogBox
            (ptr-read
              (int->ptr (cast addr : u64) : (Ptr CompilerLoadTliCatalogBox)))]
          [total-bundles : i64
            (tli_hydrate.tli-multi-bundle-count (& holder.multi))]
          [pkg-bundles : i64
            (if holder.multi.has-stdlib-bundle
              (- total-bundles 1)
              total-bundles)]
          [hydrated-pkg : i64
            (tli_hydrate.tli-multi-hydrated-package-bundle-count
              (& holder.multi))]
          [base : (MutPtr i64)
            (ptr-cast (__tl_array-data state.tli-catalog-ptr) : (MutPtr i64))]
          (ptr-write! (ptr-offset base 1) 1)
          (ptr-write! (ptr-offset base 2) pkg-bundles)
          (ptr-write! (ptr-offset base 3) hydrated-pkg)
          (ptr-write! (ptr-offset base 4) holder.facts.hydrated-module-count)
          (ptr-write! (ptr-offset base 5) holder.package-tli-hits)
          (ptr-write! base 0)
          (tli_hydrate.tli-multi-catalog-release! (& holder.multi)))))))

(define (compiler-load-session-state-tli-ensure-box!
  [state : (& CompilerLoadSessionState)]) : i64
  (let
    [existing : i64 (array-ref state.tli-catalog-ptr 0)]
    (if (!= existing 0)
      existing
      (let
        [enclosing : i64 (arena.tl_arena_current)]
        [root-arena : i64 (arena.tl_arena_make)]
        (unsafe
          (arena.tl_arena_set root-arena))
        (let
          [multi : tli_hydrate.TliMultiCatalog
            (tli_hydrate.tli-multi-catalog-new root-arena)]
          [facts : tli_hydrate.TliHydratedFacts
            (tli_hydrate.tli-hydrated-facts-new 0)]
          [cell : (__tl_dyn-array CompilerLoadTliCatalogBox)
            (__tl_make-array CompilerLoadTliCatalogBox 1)]
          (set!
            (array-ref cell 0)
            (CompilerLoadTliCatalogBox multi facts (svec.new) 0))
          (let
            [addr : i64
              (unsafe
                (cast (ptr->int (__tl_array-data cell)) : i64))]
            ;; On-demand O2 / SPMD compact-IR hydration reads every attached
            ;; bundle through the box's multi-catalog.
            (set!
              (array-ref cell 0).facts.catalog-ptr
              (+
                addr
                (comptime (offset-of (type CompilerLoadTliCatalogBox) multi))))
            (unsafe
              (arena.tl_arena_set enclosing)
              (let
                [base : (MutPtr i64)
                  (ptr-cast
                    (__tl_array-data state.tli-catalog-ptr)
                    : (MutPtr i64))]
                (ptr-write! base addr)
                (ptr-write! (ptr-offset base 1) 0)
                (ptr-write! (ptr-offset base 2) 0)
                (ptr-write! (ptr-offset base 3) 0)
                (ptr-write! (ptr-offset base 4) 0)
                (ptr-write! (ptr-offset base 5) 0)))
            addr))))))

(define (compiler-load-session-graph-debug-disabled?
  [state : (& CompilerLoadSessionState)]) : bool
  (match (& (array-ref state.package-graph-inputs 0))
    [(Absent) false]
    [(Present _ _ _ disabled) disabled]))

(define (compiler-load-session-state-set-package-graph-inputs!
  [state : (& CompilerLoadSessionState)]
  [target : target_cfg.CompilerTargetCfg]
  [cfgs : sym_i64_env.SymI64Env]
  [roots : (& svec.Vec)]
  [disable-debug : bool]) : unit
  (compiler-load-session-state-tli-ensure-box! state)
  (in-arena
    (unsafe
      (arena.from-raw-handle (compiler-load-session-state-tli-arena state)))
    (owned_view.compiler-owned-cell-set!
      state.package-graph-inputs
      0
      (CompilerLoadPackageGraphInputs.Present
        target
        (cfg_core.compiler-cfg-snapshot-from-env cfgs)
        (svec.clone-vec roots)
        disable-debug))))

(define (compiler-load-session-state-tli-attach-bundle!
  [state : (& CompilerLoadSessionState)]
  [bundle-arena : i64]
  [is-stdlib : bool]
  [package-name : String]
  [package-version : String]
  [package-root : String]
  [archive-path : String]
  [spmd-callables : tlci.TlciSpmdCallables]
  [directory : tli_codec.TliDirectory]
  [cfg-digest : (& (Array u8 32))]
  [cfgs : sym_i64_env.SymI64Env]) : tli_hydrate.TliMultiAttachResult
  (let
    [addr : i64 (compiler-load-session-state-tli-ensure-box! state)]
    (unsafe
      (let
        [p-ro : (Ptr CompilerLoadTliCatalogBox)
          (int->ptr (cast addr : u64) : (Ptr CompilerLoadTliCatalogBox))]
        [p-rw : (MutPtr CompilerLoadTliCatalogBox)
          (int->ptr (cast addr : u64) : (MutPtr CompilerLoadTliCatalogBox))]
        [holder : CompilerLoadTliCatalogBox (ptr-read p-ro)]
        (match holder
          [(CompilerLoadTliCatalogBox multi-v facts-v needed-v hits-v)
            (let
              [res : tli_hydrate.TliMultiAttachResult
                (tli_hydrate.tli-multi-catalog-attach-bundle!
                  (&mut multi-v)
                  bundle-arena
                  is-stdlib
                  package-name
                  package-version
                  package-root
                  archive-path
                  spmd-callables
                  directory
                  cfg-digest
                  cfgs)]
              (ptr-write!
                p-rw
                (CompilerLoadTliCatalogBox multi-v facts-v needed-v hits-v))
              res)])))))

(define (compiler-load-session-state-tli-attach!
  [state : (& CompilerLoadSessionState)]
  [tli-arena : i64]
  [_sysroot-dir : String]
  [archive-path : String]
  [catalog : tli_hydrate.TliCatalog]
  [cfgs : sym_i64_env.SymI64Env]) : unit
  (let
    [storage-arena : arena.Arena
      (unsafe
        (arena.from-raw-handle tli-arena))]
    [decoded : (__tl_dyn-array bool)
      (in-arena
        storage-arena
        (tli_hydrate.tli-catalog-decoded-flags (& catalog)))]
    [owned-cell : (__tl_dyn-array i64)
      (in-arena storage-arena (__tl_make-array catalog.owned-bytes))]
    (compiler-load-session-state-tli-attach-stdlib!
      state
      tli-arena
      true
      archive-path
      catalog.directory
      (& catalog.cfg-digest)
      cfgs
      catalog.records
      decoded
      owned-cell)))

(define (compiler-load-session-state-tli-attach-stdlib!
  [state : (& CompilerLoadSessionState)]
  [tli-arena : i64]
  [owns-arena : bool]
  [archive-path : String]
  [directory : tli_codec.TliDirectory]
  [cfg-digest : (& (Array u8 32))]
  [cfgs : sym_i64_env.SymI64Env]
  [records : (__tl_dyn-array tli.TliModuleRecord)]
  [record-decoded : (__tl_dyn-array bool)]
  [owned-bytes-cell : (__tl_dyn-array i64)]) : unit
  (compiler-load-session-state-tli-release! state)
  (let
    [addr : i64 (compiler-load-session-state-tli-ensure-box! state)]
    (unsafe
      (let
        [p-ro : (Ptr CompilerLoadTliCatalogBox)
          (int->ptr (cast addr : u64) : (Ptr CompilerLoadTliCatalogBox))]
        [p-rw : (MutPtr CompilerLoadTliCatalogBox)
          (int->ptr (cast addr : u64) : (MutPtr CompilerLoadTliCatalogBox))]
        [holder : CompilerLoadTliCatalogBox (ptr-read p-ro)]
        (match holder
          [(CompilerLoadTliCatalogBox multi-v facts-v needed-v hits-v)
            (let
              [res : tli_hydrate.TliMultiAttachResult
                (tli_hydrate.tli-multi-catalog-attach-stdlib-bundle!
                  (&mut multi-v)
                  tli-arena
                  owns-arena
                  archive-path
                  directory
                  cfg-digest
                  cfgs
                  records
                  record-decoded
                  owned-bytes-cell)]
              (ptr-write!
                p-rw
                (CompilerLoadTliCatalogBox multi-v facts-v needed-v hits-v))
              (match res
                [(Ok _) unit]
                [(Err _)
                  (compiler-load-session-state-tli-release! state)
                  (when
                    (and owns-arena (> tli-arena 0))
                    (arena.tl_arena_destroy tli-arena))]))])))))

(define (compiler-load-session-state-tli-attach-borrowed-bundle!
  [state : (& CompilerLoadSessionState)]
  [bundle-arena : i64]
  [is-stdlib : bool]
  [package-name : String]
  [package-version : String]
  [package-root : String]
  [archive-path : String]
  [directory : tli_codec.TliDirectory]
  [cfg-digest : (& (Array u8 32))]
  [cfgs : sym_i64_env.SymI64Env]
  [records : (__tl_dyn-array tli.TliModuleRecord)]
  [record-decoded : (__tl_dyn-array bool)]
  [owned-bytes-cell : (__tl_dyn-array i64)]) : tli_hydrate.TliMultiAttachResult
  (let
    [addr : i64 (compiler-load-session-state-tli-ensure-box! state)]
    (unsafe
      (let
        [p-ro : (Ptr CompilerLoadTliCatalogBox)
          (int->ptr (cast addr : u64) : (Ptr CompilerLoadTliCatalogBox))]
        [p-rw : (MutPtr CompilerLoadTliCatalogBox)
          (int->ptr (cast addr : u64) : (MutPtr CompilerLoadTliCatalogBox))]
        [holder : CompilerLoadTliCatalogBox (ptr-read p-ro)]
        (match holder
          [(CompilerLoadTliCatalogBox multi-v facts-v needed-v hits-v)
            (let
              [res : tli_hydrate.TliMultiAttachResult
                (tli_hydrate.tli-multi-catalog-attach-borrowed-bundle!
                  (&mut multi-v)
                  bundle-arena
                  is-stdlib
                  package-name
                  package-version
                  package-root
                  archive-path
                  directory
                  cfg-digest
                  cfgs
                  records
                  record-decoded
                  owned-bytes-cell)]
              (ptr-write!
                p-rw
                (CompilerLoadTliCatalogBox multi-v facts-v needed-v hits-v))
              res)])))))

(define (compiler-load-session-state-tli-hydrated-any?
  [state : (& CompilerLoadSessionState)]) : bool
  (let
    [addr : i64 (array-ref state.tli-catalog-ptr 0)]
    (if (= addr 0)
      false
      (unsafe
        (let
          [holder : CompilerLoadTliCatalogBox
            (ptr-read
              (int->ptr (cast addr : u64) : (Ptr CompilerLoadTliCatalogBox)))]
          (> holder.facts.hydrated-module-count 0))))))

(define (compiler-load-session-state-tli-archive-paths
  [state : (& CompilerLoadSessionState)]) : (__tl_dyn-array String)
  (let
    [addr : i64 (array-ref state.tli-catalog-ptr 0)]
    (if (= addr 0)
      (__tl_make-array String 0)
      (unsafe
        (let
          [holder : CompilerLoadTliCatalogBox
            (ptr-read
              (int->ptr (cast addr : u64) : (Ptr CompilerLoadTliCatalogBox)))]
          (if (> holder.facts.hydrated-module-count 0)
            (tli_hydrate.tli-multi-hydrated-archive-paths (& holder.multi))
            (__tl_make-array String 0)))))))

(define (compiler-load-session-state-tli-archive-path
  [state : (& CompilerLoadSessionState)]) : String
  (let
    [paths : (__tl_dyn-array String)
      (compiler-load-session-state-tli-archive-paths state)]
    (if (> (array-length paths) 0)
      (string.copy (& (array-ref paths (- (array-length paths) 1))))
      "")))

(define (compiler-load-session-state-tli-stdlib-hydrated?
  [state : (& CompilerLoadSessionState)]) : bool
  (let
    [addr : i64 (array-ref state.tli-catalog-ptr 0)]
    (if (= addr 0)
      false
      (unsafe
        (let
          [holder : CompilerLoadTliCatalogBox
            (ptr-read
              (int->ptr (cast addr : u64) : (Ptr CompilerLoadTliCatalogBox)))]
          (tli_hydrate.tli-multi-stdlib-hydrated? (& holder.multi)))))))

(define (compiler-load-session-state-hydrated-stdlib-sha256
  [state : (& CompilerLoadSessionState)]) : String
  (unless (compiler-load-session-state-tli-stdlib-hydrated? state) (return ""))
  (unsafe
    (let
      [holder : CompilerLoadTliCatalogBox
        (ptr-read
          (int->ptr
            (cast (array-ref state.tli-catalog-ptr 0) : u64)
            : (Ptr CompilerLoadTliCatalogBox)))]
      (tli_codec.tli-directory-snapshot-sha256
        (&
          (array-ref
            holder.multi.bundles.slots
            holder.multi.stdlib-bundle-index).directory)))))

(define (compiler-load-session-state-tli-startup-symbols
  [state : (& CompilerLoadSessionState)]) : (__tl_dyn-array String)
  (let
    [addr : i64 (array-ref state.tli-catalog-ptr 0)]
    (if (= addr 0)
      (__tl_make-array String 0)
      (unsafe
        (let
          [holder : CompilerLoadTliCatalogBox
            (ptr-read
              (int->ptr (cast addr : u64) : (Ptr CompilerLoadTliCatalogBox)))]
          (if (> holder.facts.hydrated-module-count 0)
            (tli_hydrate.tli-multi-startup-archive-symbols (& holder.multi))
            (__tl_make-array String 0)))))))

(define (compiler-load-session-state-tli-facts-ptr
  [state : (& CompilerLoadSessionState)]) : i64
  (let
    [addr : i64 (array-ref state.tli-catalog-ptr 0)]
    (if (= addr 0)
      0
      (unsafe
        (let
          [box-ptr : (Ptr CompilerLoadTliCatalogBox)
            (int->ptr (cast addr : u64) : (Ptr CompilerLoadTliCatalogBox))]
          [holder : CompilerLoadTliCatalogBox (ptr-read box-ptr)]
          (if (> holder.facts.hydrated-module-count 0)
            (+
              addr
              (-
                (cast (ptr->int (ptr-addr-of holder.facts)) : i64)
                (cast (ptr->int (ptr-addr-of holder)) : i64)))
            0))))))

;; Only the executable file driver runs the matching post-expansion projection.
;; Arm the next parsed file after the implicit prelude, never a dependency.
(define (compiler-load-plan-entry-projection!
  [state : (& CompilerLoadSessionState)]) : unit
  (let
    [addr : i64 (compiler-load-session-state-tli-facts-ptr state)]
    (when
      (!= addr 0)
      (unsafe
        (set!
          (deref
            (int->ptr (cast addr : u64) : (MutPtr tli_hydrate.TliHydratedFacts))).projection-root
          -2)))))

;; A closed entry has only named module access. Keep the ordinary full
;; declaration route for open imports, generators and source dependencies.
;; Exports need even unused externs for linker symbol collision checks, and
;; SPMD callables and templates can introduce new references after expansion.
(define (compiler-load-entry-projection!
  [state : (& CompilerLoadSessionState)]
  [decls : (& ast.AstDeclList)]) : unit
  (let
    [addr : i64 (array-ref state.tli-catalog-ptr 0)]
    (when (= addr 0) (return unit))
    (unsafe
      (let
        [holder : (MutPtr CompilerLoadTliCatalogBox)
          (int->ptr (cast addr : u64) : (MutPtr CompilerLoadTliCatalogBox))]
        [root : i64 -1]
        (unless (= (deref holder).facts.projection-root -2) (return unit))
        (set! (deref holder).facts.projection-root -1)
        (for [i (iterator.range 0 decls.len)]
          (match (ast.ast-decl-list-ref-borrowed decls i)
            [(Import _ (Spec (Module) path _ _ _))
              (when (>= root 0) (return unit))
              (let
                [catalog : CompilerLoadTliCatalogBox
                  (ptr-read
                    (int->ptr
                      (cast addr : u64)
                      : (Ptr CompilerLoadTliCatalogBox)))]
                (set!
                  root
                  (tli_hydrate.tli-multi-catalog-find-module
                    (& catalog.multi)
                    path)))
              (when (< root 0) (return unit))]
            [(DefFn _ _ params _ _ (No))
              (when
                (or
                  (ast.ast-decl-comptime-only?
                    (ast.ast-decl-list-ref-borrowed decls i))
                  (parser.ast-param-list-has-comptime? params))
                (return unit))]
            [_ (return unit)]))
        (set! (deref holder).facts.projection-root root)))))

(define (compiler-load-session-state-tli-catalog-ptr
  [state : (& CompilerLoadSessionState)]) : i64
  (let
    [addr : i64 (array-ref state.tli-catalog-ptr 0)]
    (if (= addr 0)
      0
      (unsafe
        (let
          [holder : CompilerLoadTliCatalogBox
            (ptr-read
              (int->ptr (cast addr : u64) : (Ptr CompilerLoadTliCatalogBox)))]
          (if (> holder.facts.hydrated-module-count 0)
            (+
              addr
              (comptime (offset-of (type CompilerLoadTliCatalogBox) multi)))
            0))))))

(define (compiler-load-tli-addr-has-module?
  [addr : i64]
  [module-name : (& str)]) : bool
  (if (= addr 0)
    false
    (unsafe
      (let
        [holder : CompilerLoadTliCatalogBox
          (ptr-read
            (int->ptr (cast addr : u64) : (Ptr CompilerLoadTliCatalogBox)))]
        (tli_hydrate.tli-multi-catalog-has-module? (& holder.multi) module-name)))))

(define (compiler-load-session-state-tli-module-sha256
  [state : (& CompilerLoadSessionState)]
  [module-name : (& str)]) : tli_hydrate.TliOptionalDigest
  (let
    [addr : i64 (array-ref state.tli-catalog-ptr 0)]
    (if (= addr 0)
      (tli_hydrate.TliOptionalDigest.None)
      (unsafe
        (let
          [holder : CompilerLoadTliCatalogBox
            (ptr-read
              (int->ptr (cast addr : u64) : (Ptr CompilerLoadTliCatalogBox)))]
          (tli_hydrate.tli-multi-catalog-module-sha256
            (& holder.multi)
            module-name))))))

(define (compiler-load-session-state-tli-has-package-root?
  [state : (& CompilerLoadSessionState)]
  [package-root : (& str)]) : bool
  (let
    [addr : i64 (array-ref state.tli-catalog-ptr 0)]
    (if (= addr 0)
      false
      (unsafe
        (let
          [holder : CompilerLoadTliCatalogBox
            (ptr-read
              (int->ptr (cast addr : u64) : (Ptr CompilerLoadTliCatalogBox)))]
          (tli_hydrate.tli-multi-catalog-has-package-root?
            (& holder.multi)
            package-root))))))

;; Bundled modules that the bundled MODULE-NAME imports, as indices into
;; INDEX-OF.
(define (compiler-load-tli-addr-import-indices
  [addr : i64]
  [index-of : (& load_path_map.Map)]
  [module-name : (& str)]) : (__tl_dyn-array i64)
  (let
    [imports : svec.Vec
      (unsafe
        (let
          [holder : CompilerLoadTliCatalogBox
            (ptr-read
              (int->ptr (cast addr : u64) : (Ptr CompilerLoadTliCatalogBox)))]
          (tli_hydrate.tli-multi-catalog-module-import-names
            (& holder.multi)
            module-name)))]
    [out : (__tl_dyn-array i64) (__tl_make-array i64 (svec.len (& imports)))]
    (for [k (iterator.range 0 (svec.len (& imports)))]
      (set!
        (array-ref out k)
        (load_path_map.get-value-or index-of (svec.get (& imports) k "") -1)))
    out))

;; Load each `--extra-tli` module from source when ENTRY-PATH's import resolves
;; it to a readable file. A bundle is built for its own compile's cfg, so it
;; lacks the `(cfg test ...)` items that test code reaches. A module without
;; readable source stays served by its bundle, and when another bundled module
;; imports it, so does everything it imports: hydrating it needs them. A bundle
;; root (the producer's entry, imported by no bundled module) does not pin its
;; imports, or the producer's `main` would pin the whole bundle.
(define (compiler-load-session-state-tli-prefer-readable-sources!
  [state : (& CompilerLoadSessionState)]
  [entry-path : (& str)]
  [stdlib-roots : (& svec.Vec)]) : unit
  (let
    [addr : i64 (array-ref state.tli-catalog-ptr 0)]
    (when
      (!= addr 0)
      (let
        [p-ro : (Ptr CompilerLoadTliCatalogBox)
          (unsafe
            (int->ptr (cast addr : u64) : (Ptr CompilerLoadTliCatalogBox)))]
        [names : svec.Vec
          (unsafe
            (let
              [holder : CompilerLoadTliCatalogBox (ptr-read p-ro)]
              (tli_hydrate.tli-multi-catalog-extra-module-names
                (& holder.multi))))]
        [count : i64 (svec.len (& names))]
        [index-of : load_path_map.Map (load_path_map.with-capacity count)]
        [readable : (__tl_dyn-array bool) (__tl_make-array bool count)]
        [imported : (__tl_dyn-array bool) (__tl_make-array bool count)]
        [kept : (__tl_dyn-array bool) (__tl_make-array bool count)]
        [pending : (__tl_dyn-array i64) (__tl_make-array i64 count)]
        [pending-len : i64 0]
        [deps-of : (__tl_dyn-array (__tl_dyn-array i64))
          (__tl_make-array (__tl_dyn-array i64) count)]
        [import-root : String (compiler-load-dirname entry-path)]
        (for [i (iterator.range 0 count)]
          (let
            [name : String (svec.get (& names) i "")]
            (load_path_map.insert-ref! (&mut index-of) (string.copy (& name)) i)
            (set!
              (array-ref readable i)
              (match (compiler-load-resolve-module-import-with-roots
                entry-path
                (string.copy (& import-root))
                (& name)
                stdlib-roots)
                [(Ok path)
                  (match (io.try-file-exists? (& path))
                    [(OkIoBool found) found]
                    [(ErrIoBool _) false])]
                [_ false]))))
        (for [i (iterator.range 0 count)]
          (let
            [deps : (__tl_dyn-array i64)
              (compiler-load-tli-addr-import-indices
                addr
                (& index-of)
                (& (svec.get (& names) i "")))]
            (for [k (iterator.range 0 (array-length deps))]
              (when
                (>= (array-ref deps k) 0)
                (set! (array-ref imported (array-ref deps k)) true)))
            (set! (array-ref deps-of i) deps)))
        (for [i (iterator.range 0 count)]
          (when
            (and (not (array-ref readable i)) (array-ref imported i))
            (set! (array-ref kept i) true)
            (set! (array-ref pending pending-len) i)
            (+= pending-len 1)))
        (let
          [head : i64 0]
          (while (< head pending-len)
            (let
              [deps : (& deps-of (__tl_dyn-array i64))
                (& (array-ref deps-of (array-ref pending head)))]
              (for [k (iterator.range 0 (array-length deps))]
                (let
                  [j : i64 (array-ref deps k)]
                  (when
                    (and (>= j 0) (not (array-ref kept j)))
                    (set! (array-ref kept j) true)
                    (set! (array-ref pending pending-len) j)
                    (+= pending-len 1))))
              (+= head 1))))
        (for [i (iterator.range 0 count)]
          (when
            (and (array-ref readable i) (not (array-ref kept i)))
            (unsafe
              (let
                [p-rw : (MutPtr CompilerLoadTliCatalogBox)
                  (int->ptr
                    (cast addr : u64)
                    : (MutPtr CompilerLoadTliCatalogBox))]
                [holder : CompilerLoadTliCatalogBox (ptr-read p-ro)]
                (match holder
                  [(CompilerLoadTliCatalogBox multi-v facts-v needed-v hits-v)
                    (tli_hydrate.tli-multi-catalog-forget-module!
                      (&mut multi-v)
                      (& (svec.get (& names) i "")))
                    (ptr-write!
                      p-rw
                      (CompilerLoadTliCatalogBox
                        multi-v
                        facts-v
                        needed-v
                        hits-v))])))))))))

(define (compiler-load-tli-addr-module-path
  [addr : i64]
  [module-name : (& str)]) : String
  (if (compiler-load-tli-addr-has-module? addr module-name)
    (if (compiler-load-string-prefix-at? module-name "stdlib." 0)
      (compiler-load-dotted-module-path-uncached module-name)
      (str_cat.str-cat "tli:" (string.copy module-name)))
    ""))

(define (compiler-load-tli-addr-contains-path? [addr : i64] [path : (& str)]) : bool
  (cond
    [(= addr 0) false]
    [(compiler-load-string-prefix-at? path "tli:" 0)
      (let
        [mod-name : String
          (string.substring path 4 (- (string.string-length path) 4))]
        (compiler-load-tli-addr-has-module? addr (& mod-name)))]
    [(compiler-load-stdlib-import? path)
      (let
        [mod-name : String (compiler-load-canonical-module-id-from-path path)]
        (compiler-load-tli-addr-has-module? addr (& mod-name)))]
    [else false]))

(define (compiler-load-session-state-tli-has-module?
  [state : (& CompilerLoadSessionState)]
  [module-name : (& str)]) : bool
  (compiler-load-tli-addr-has-module?
    (array-ref state.tli-catalog-ptr 0)
    module-name))

(define (compiler-load-session-state-tli-module-path
  [state : (& CompilerLoadSessionState)]
  [module-name : (& str)]) : String
  (compiler-load-tli-addr-module-path
    (array-ref state.tli-catalog-ptr 0)
    module-name))

(define (compiler-load-session-state-tli-contains-path?
  [state : (& CompilerLoadSessionState)]
  [path : (& str)]) : bool
  (compiler-load-tli-addr-contains-path?
    (array-ref state.tli-catalog-ptr 0)
    path))

(define compiler-load-tli-hydration-error-prefix : String
  "compiler-load: TLI hydration failed: ")

(define (compiler-load-tli-hydration-diagnostic
  [diag : (& cdiag.CompilerDiagnostic)]) : (Box cdiag.CompilerDiagnostic)
  (box
    (cdiag.compiler-diagnostic-with-message
      diag
      (str_cat.str-cat
        (string.copy (& compiler-load-tli-hydration-error-prefix))
        (cdiag.compiler-diagnostic-message diag)))))

(define (compiler-load-session-state-tli-hydrate-module!
  [state : (& state CompilerLoadSessionState)]
  [module-name : (& str)]
  [seen : sym_i64_env.SymI64Env]
  [stdlib-roots : (& svec.Vec)]
  [cfgs : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]) : ResultCompilerLoadWithPaths
  (let
    [addr : i64 (array-ref state.tli-catalog-ptr 0)]
    (if (= addr 0)
      (Err
        (box
          (cdiag.compiler-diagnostic-at-start
            ""
            "compiler-load: TLI hydration failed: catalog is inactive")))
      (let
        [enclosing : i64 (arena.tl_arena_current)]
        [prev-pools : ast.AstPoolSelection (ast.ast-pool-selection-save)]
        ;; Ensure builtin intern IDs (such as `cbi.compiler-builtin-id-fix-empty`)
        ;; match the active intern table before hydrating preludes without parsing.
        (cbi.compiler-builtin-initialize-for-parse!)
        (unsafe
          (ast.ast-node-pool-context-install! pools))
        (let
          [projected : tli_hydrate.TliProjectClosureResult
            (unsafe
              (let
                [p-ro : (Ptr CompilerLoadTliCatalogBox)
                  (int->ptr (cast addr : u64) : (Ptr CompilerLoadTliCatalogBox))]
                [p-rw : (MutPtr CompilerLoadTliCatalogBox)
                  (int->ptr
                    (cast addr : u64)
                    : (MutPtr CompilerLoadTliCatalogBox))]
                [holder : CompilerLoadTliCatalogBox (ptr-read p-ro)]
                (match holder
                  [(CompilerLoadTliCatalogBox multi-v facts-v needed-v hits-v)
                    (let
                      [out : tli_hydrate.TliProjectClosureResult
                        (tli_hydrate.tli-multi-project-module-closure!
                          (&mut multi-v)
                          (&mut facts-v)
                          module-name
                          seen
                          pools)]
                      (ptr-write!
                        p-rw
                        (CompilerLoadTliCatalogBox
                          multi-v
                          facts-v
                          needed-v
                          hits-v))
                      out)])))]
          (ast.ast-node-pool-context-capture-writes! pools)
          (unsafe
            (ast.ast-pool-selection-restore! prev-pools))
          (unsafe
            (arena.tl_arena_set enclosing))
          (match projected
            [(Ok decls paths modules next-seen)
              (compiler-load-session-state-note-tli-stdlib-paths!
                state
                (& paths))
              (compiler-load-tli-complete-source-stdlib!
                state
                ""
                stdlib-roots
                cfgs
                pools
                decls
                paths
                modules
                next-seen)]
            [(Err failure)
              (Err
                (box
                  (cdiag.compiler-diagnostic-at-start
                    (string.copy module-name)
                    (str_cat.str-cat
                      (string.copy (& compiler-load-tli-hydration-error-prefix))
                      (string.copy (& failure.message))))))]))))))

(define (compiler-load-session-state-tli-hydrate-package-file!
  [state : (& state CompilerLoadSessionState)]
  [package-root : (& str)]
  [owned-path : (& str)]
  [candidate-module : (& str)]
  [seen : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]) : ResultCompilerLoadPackageTliHydrate
  (let
    [addr : i64 (array-ref state.tli-catalog-ptr 0)]
    (if (= addr 0)
      (ResultCompilerLoadPackageTliHydrate.Missing)
      (let
        [enclosing : i64 (arena.tl_arena_current)]
        [prev-pools : ast.AstPoolSelection (ast.ast-pool-selection-save)]
        (cbi.compiler-builtin-initialize-for-parse!)
        (unsafe
          (ast.ast-node-pool-context-install! pools))
        (let
          [result : ResultCompilerLoadPackageTliHydrate
            (unsafe
              (let
                [p-ro : (Ptr CompilerLoadTliCatalogBox)
                  (int->ptr (cast addr : u64) : (Ptr CompilerLoadTliCatalogBox))]
                [p-rw : (MutPtr CompilerLoadTliCatalogBox)
                  (int->ptr
                    (cast addr : u64)
                    : (MutPtr CompilerLoadTliCatalogBox))]
                [holder : CompilerLoadTliCatalogBox (ptr-read p-ro)]
                (match holder
                  [(CompilerLoadTliCatalogBox multi-v facts-v needed-v hits-v)
                    (let
                      [gids : (__tl_dyn-array i64)
                        (tli_hydrate.tli-multi-catalog-find-package-gids
                          (& multi-v)
                          package-root
                          owned-path
                          candidate-module)]
                      (if (= (array-length gids) 0)
                        (begin
                          (ptr-write!
                            p-rw
                            (CompilerLoadTliCatalogBox
                              multi-v
                              facts-v
                              needed-v
                              hits-v))
                          (ResultCompilerLoadPackageTliHydrate.Missing))
                        (let
                          [primary-name : String
                            (tli_hydrate.tli-multi-catalog-module-name-at
                              (& multi-v)
                              (array-ref gids 0))]
                          [primary-mod-id : i64 (ci.intern primary-name)]
                          [projected : tli_hydrate.TliProjectClosureResult
                            (tli_hydrate.tli-multi-project-gids-closure!
                              (&mut multi-v)
                              (&mut facts-v)
                              (& gids)
                              seen
                              pools)]
                          [next-hits : i64
                            (match (& projected)
                              [(Ok _ _ _ _) (+ hits-v 1)]
                              [_ hits-v])]
                          (ptr-write!
                            p-rw
                            (CompilerLoadTliCatalogBox
                              multi-v
                              facts-v
                              needed-v
                              next-hits))
                          (match projected
                            [(Ok decls paths modules next-seen)
                              (ResultCompilerLoadPackageTliHydrate.Ok
                                decls
                                paths
                                modules
                                next-seen
                                primary-mod-id)]
                            [(Err failure)
                              (ResultCompilerLoadPackageTliHydrate.Err
                                (box
                                  (cdiag.compiler-diagnostic-package-at-start
                                    CacheIntegrity
                                    (string.copy owned-path)
                                    (str_cat.str-cat
                                      (string.copy
                                        (&
                                          compiler-load-tli-hydration-error-prefix))
                                      (string.copy (& failure.message))))))]))))])))]
          (ast.ast-node-pool-context-capture-writes! pools)
          (unsafe
            (ast.ast-pool-selection-restore! prev-pools))
          (unsafe
            (arena.tl_arena_set enclosing))
          (match result
            [(ResultCompilerLoadPackageTliHydrate.Ok
              decls
              paths
              modules
              next-seen
              primary-mod-id)
              (compiler-load-session-state-note-tli-stdlib-paths!
                state
                (& paths))
              (ResultCompilerLoadPackageTliHydrate.Ok
                decls
                paths
                modules
                next-seen
                primary-mod-id)]
            [(ResultCompilerLoadPackageTliHydrate.Missing)
              (ResultCompilerLoadPackageTliHydrate.Missing)]
            [(ResultCompilerLoadPackageTliHydrate.Err diag)
              (ResultCompilerLoadPackageTliHydrate.Err diag)]))))))

(define (compiler-load-session-state-tli-take-pending-source-stdlib!
  [state : (& CompilerLoadSessionState)]) : (__tl_dyn-array String)
  (let
    [addr : i64 (array-ref state.tli-catalog-ptr 0)]
    (if (= addr 0)
      (__tl_make-array String 0)
      (unsafe
        (let
          [p-ro : (Ptr CompilerLoadTliCatalogBox)
            (int->ptr (cast addr : u64) : (Ptr CompilerLoadTliCatalogBox))]
          [p-rw : (MutPtr CompilerLoadTliCatalogBox)
            (int->ptr (cast addr : u64) : (MutPtr CompilerLoadTliCatalogBox))]
          [holder : CompilerLoadTliCatalogBox (ptr-read p-ro)]
          (match holder
            [(CompilerLoadTliCatalogBox multi-v facts-v needed-v hits-v)
              (let
                [out : (__tl_dyn-array String)
                  (tli_hydrate.tli-multi-take-pending-source-stdlib!
                    (&mut multi-v))]
                (ptr-write!
                  p-rw
                  (CompilerLoadTliCatalogBox multi-v facts-v needed-v hits-v))
                out)]))))))

(define (compiler-load-session-state-tli-note-source-stdlib-needed!
  [state : (& CompilerLoadSessionState)]
  [module-name : (& str)]) : unit
  (let
    [addr : i64 (array-ref state.tli-catalog-ptr 0)]
    (when
      (!= addr 0)
      (unsafe
        (let
          [p-ro : (Ptr CompilerLoadTliCatalogBox)
            (int->ptr (cast addr : u64) : (Ptr CompilerLoadTliCatalogBox))]
          [p-rw : (MutPtr CompilerLoadTliCatalogBox)
            (int->ptr (cast addr : u64) : (MutPtr CompilerLoadTliCatalogBox))]
          [holder : CompilerLoadTliCatalogBox (ptr-read p-ro)]
          (match holder
            [(CompilerLoadTliCatalogBox multi-v facts-v needed-v hits-v)
              (let
                [found : bool false]
                (for [i (iterator.range 0 (svec.len (& needed-v)))]
                  (when
                    (string.eq (& (array-ref needed-v.slots i)) module-name)
                    (set! found true)))
                (unless
                  found
                  (in-arena
                    (arena.from-raw-handle multi-v.root-arena)
                    (svec.push-ref! (&mut needed-v) (string.copy module-name))))
                (ptr-write!
                  p-rw
                  (CompilerLoadTliCatalogBox multi-v facts-v needed-v hits-v)))]))))))

(define (compiler-load-session-state-tli-source-stdlib-needed
  [state : (& CompilerLoadSessionState)]) : (__tl_dyn-array String)
  (let
    [addr : i64 (array-ref state.tli-catalog-ptr 0)]
    (if (= addr 0)
      (__tl_make-array String 0)
      (unsafe
        (let
          [holder : CompilerLoadTliCatalogBox
            (ptr-read
              (int->ptr (cast addr : u64) : (Ptr CompilerLoadTliCatalogBox)))]
          [n : i64 (svec.len (& holder.source-stdlib-needed))]
          [out : (__tl_dyn-array String) (__tl_make-array String n)]
          (for [i (iterator.range 0 n)]
            (set!
              (array-ref out i)
              (string.copy (& (array-ref holder.source-stdlib-needed.slots i)))))
          out)))))

(define (compiler-load-tli-active?) : bool
  (compiler-load-session-state-tli-active?
    (& compiler-load-active-session-state)))

(define (compiler-load-tli-release!) : unit
  (compiler-load-session-state-tli-release!
    (& compiler-load-active-session-state)))

(define (compiler-load-tli-facts-ptr) : i64
  (compiler-load-session-state-tli-facts-ptr
    (& compiler-load-active-session-state)))

(define (compiler-load-tli-has-module? [module-name : (& str)]) : bool
  (compiler-load-session-state-tli-has-module?
    (& compiler-load-active-session-state)
    module-name))

(define (compiler-load-standalone-session-state-new) : CompilerLoadSessionState
  (compiler-load-session-state-new-with-standalone-reset-safety true))

(define (compiler-load-session-state-dependency-catalog
  [state : CompilerLoadSessionState]) : CompilerLoadDependencyCatalogRegistry
  state.dependency-catalog)

(define (compiler-load-session-state-set-dependency-tlci-force-source!
  [state : CompilerLoadSessionState]
  [force-source : bool]) : unit
  (compiler-load-session-state-bool-cell-set!
    state.dependency-tlci-force-source
    force-source))

(define (compiler-load-session-state-dependency-tlci-force-source?
  [state : (& state CompilerLoadSessionState)]) : bool
  (compiler-load-session-state-bool-cell-get state.dependency-tlci-force-source))

(define (compiler-load-dependency-tlci-force-source?) : bool
  (compiler-load-session-state-dependency-tlci-force-source?
    (& compiler-load-active-session-state)))

(define (compiler-load-session-state-dependency-catalog-handle
  [state : (& CompilerLoadSessionState)]) : CompilerLoadDependencyCatalogHandle
  (CompilerLoadDependencyCatalogHandle
    (cast
      (unsafe
        (ptr->int
          (ptr-cast
            (__tl_array-data state.dependency-catalog.entries)
            : (Ptr CompilerLoadDependencyCatalogList))))
      : i64)
    (cast
      (unsafe
        (ptr->int
          (ptr-cast
            (__tl_array-data state.dependency-catalog.generation)
            : (Ptr i64))))
      : i64)))

(define (compiler-load-dependency-catalog-handle-items
  [handle : CompilerLoadDependencyCatalogHandle]) : CompilerLoadDependencyCatalogList
  (unsafe
    (ptr-read
      (int->ptr
        (cast handle.entries-address : u64)
        : (Ptr CompilerLoadDependencyCatalogList)))))

(define (compiler-load-dependency-catalog-handle-generation
  [handle : CompilerLoadDependencyCatalogHandle]) : i64
  (unsafe
    (ptr-read (int->ptr (cast handle.generation-address : u64) : (Ptr i64)))))

(define (compiler-load-dependency-catalog-owner-arena
  [state : (& state CompilerLoadSessionState)]) : i64
  (array-ref state.dependency-catalog.owner-arena 0))

(define (compiler-load-dependency-catalog-owner-arena-ensure!
  [state : CompilerLoadSessionState]) : i64
  (let
    [owner : i64 (compiler-load-dependency-catalog-owner-arena state)]
    (if (> owner 0)
      owner
      (let
        [next : i64 (arena.tl_arena_make_small)]
        (set! (array-ref state.dependency-catalog.owner-arena 0) next)
        next))))

(define (compiler-load-dependency-catalog-key-eq?
  [left : (& left CompilerLoadDependencyCatalogKey)]
  [right : (& CompilerLoadDependencyCatalogKey)]) : bool
  (and
    (string.eq left.canonical-root right.canonical-root)
    (string.eq left.package-name right.package-name)
    (string.eq left.package-version right.package-version)
    (string.eq left.artifact-path right.artifact-path)
    (= left.source-digest right.source-digest)
    (= left.image-content-hash right.image-content-hash)
    (= left.host-platform right.host-platform)
    (= left.callback-abi-version right.callback-abi-version)
    (string.eq left.compiler-identity right.compiler-identity)))

(define (compiler-load-dependency-catalog-entry-release-mapping!
  [entry : CompilerLoadDependencyCatalogEntry]) : ResultCompilerLoadDependencyCatalogUnit
  (match entry.status
    [(TrustedCode loaded)
      (let
        [_ (try (tlci_loader_support.tlci-loader-release loaded))]
        Ok)]
    [_ Ok]))

(define (compiler-load-dependency-catalog-find-root-slot
  [items : (& items CompilerLoadDependencyCatalogList)]
  [canonical-root : (& canonical-root str)]) : i64
  (for [index (iterator.range 0 items.len)]
    (let
      [entry : (& items CompilerLoadDependencyCatalogEntry)
        (& (array-ref items.slots index))]
      (when (string.eq entry.key.canonical-root canonical-root) (return index))))
  -1)

(define (compiler-load-dependency-catalog-find-key-slot
  [state : (& state CompilerLoadSessionState)]
  [key : (& CompilerLoadDependencyCatalogKey)]) : i64
  (let
    [items : (& state CompilerLoadDependencyCatalogList)
      (& (array-ref state.dependency-catalog.entries 0))]
    [slot : i64
      (compiler-load-dependency-catalog-find-root-slot items key.canonical-root)]
    (if (and
      (>= slot 0)
      (let
        [entry : (& items CompilerLoadDependencyCatalogEntry)
          (& (array-ref items.slots slot))]
        (compiler-load-dependency-catalog-key-eq? entry.key key)))
      slot
      -1)))

(define (compiler-load-dependency-catalog-grow
  [owner : i64]
  [items : (& CompilerLoadDependencyCatalogList)]) : CompilerLoadDependencyCatalogList
  (let
    [old-capacity : i64 (array-length items.slots)]
    [capacity : i64
      (if (< old-capacity 4)
        4
        (* old-capacity 2))]
    [slots : (__tl_dyn-array CompilerLoadDependencyCatalogEntry)
      (in-arena
        (unsafe
          (arena.from-raw-handle owner))
        (__tl_make-array CompilerLoadDependencyCatalogEntry capacity))]
    (for [index (iterator.range 0 items.len)]
      (set!
        (array-ref slots index)
        (owned_view.compiler-owned-array-element-shared-view items.slots index)))
    (CompilerLoadDependencyCatalogList slots items.len)))

;; `entry` and everything reachable from it must be allocated in the owner
;; arena returned by `compiler-load-dependency-catalog-owner-arena-ensure!`.
;; Exact stable-key matches reuse an existing mapping. A changed artifact for
;; the same package root replaces it after releasing the old mapping. A failed
;; release is secondary cleanup: it never replaces the load's own diagnostic.
;; The registry keeps the first such error and session release reports it once.
(define (compiler-load-dependency-catalog-record-owned!
  [state : CompilerLoadSessionState]
  [entry : CompilerLoadDependencyCatalogEntry]) : i64
  (let
    [registry : CompilerLoadDependencyCatalogRegistry
      (owned_view.compiler-owned-shared-view state.dependency-catalog)]
    [items : CompilerLoadDependencyCatalogList
      (owned_view.compiler-owned-array-element-shared-view registry.entries 0)]
    [slot : i64
      (compiler-load-dependency-catalog-find-root-slot
        (& items)
        entry.key.canonical-root)]
    (if (>= slot 0)
      (let
        [old : CompilerLoadDependencyCatalogEntry
          (owned_view.compiler-owned-array-element-shared-view items.slots slot)]
        (if (compiler-load-dependency-catalog-key-eq? old.key (& entry.key))
          slot
          (begin
            (match (compiler-load-dependency-catalog-entry-release-mapping! old)
              [(Ok) unit]
              [(Err message)
                (when
                  (=
                    (string.string-length
                      (& (array-ref registry.deferred-release-error 0)))
                    0)
                  (set!
                    (array-ref registry.deferred-release-error 0)
                    (in-arena
                      (unsafe
                        (arena.from-raw-handle
                          (compiler-load-dependency-catalog-owner-arena-ensure!
                            state)))
                      (string.copy (& message)))))])
            (set! (array-ref items.slots slot) entry)
            (set!
              (array-ref registry.generation 0)
              (+ (array-ref registry.generation 0) 1))
            slot)))
      (let
        [owner : i64
          (compiler-load-dependency-catalog-owner-arena-ensure! state)]
        [ready : CompilerLoadDependencyCatalogList
          (if (< items.len (array-length items.slots))
            items
            (compiler-load-dependency-catalog-grow owner (& items)))]
        [next-slot : i64 ready.len]
        (set! (array-ref ready.slots next-slot) entry)
        (+= ready.len 1)
        (set! (array-ref registry.entries 0) ready)
        (set!
          (array-ref registry.generation 0)
          (+ (array-ref registry.generation 0) 1))
        next-slot))))

(define (compiler-load-dependency-catalog-release-from!
  [items : CompilerLoadDependencyCatalogList]
  [index : i64]
  [first-error : String]) : String
  (if (>= index items.len)
    first-error
    (match (compiler-load-dependency-catalog-entry-release-mapping!
      (owned_view.compiler-owned-array-element-shared-view items.slots index))
      [(Ok)
        (compiler-load-dependency-catalog-release-from!
          items
          (+ index 1)
          first-error)]
      [(Err message)
        (compiler-load-dependency-catalog-release-from!
          items
          (+ index 1)
          (if (= (string.string-length first-error) 0)
            message
            first-error))])))

(define (compiler-load-session-state-dependency-catalog-release!
  [state : CompilerLoadSessionState]) : ResultCompilerLoadDependencyCatalogUnit
  (let
    [items : CompilerLoadDependencyCatalogList
      (owned_view.compiler-owned-array-element-shared-view
        state.dependency-catalog.entries
        0)]
    [owner : i64 (array-ref state.dependency-catalog.owner-arena 0)]
    ;; Copy the deferred error out of the owner arena before destroying it.
    [error : String
      (compiler-load-dependency-catalog-release-from!
        items
        0
        (string.copy
          (& (array-ref state.dependency-catalog.deferred-release-error 0))))]
    (if (> owner 0)
      (unsafe
        (arena.tl_arena_destroy owner))
      unit)
    (set! (array-ref state.dependency-catalog.owner-arena 0) 0)
    (set! (array-ref state.dependency-catalog.deferred-release-error 0) "")
    (set!
      (array-ref state.dependency-catalog.entries 0)
      (compiler-load-dependency-catalog-empty-list))
    (set!
      (array-ref state.dependency-catalog.generation 0)
      (+ (array-ref state.dependency-catalog.generation 0) 1))
    (if (= (string.string-length error) 0)
      Ok
      (Err error))))

;: PATH normalized and, when relative, joined onto CWD.
(define (compiler-load-canonical-path-at [cwd : (& str)] [path : (& str)]) : String
  (let
    [normalized : String (compiler-load-normalize-path path)]
    (if (fs.path-absolute? (& normalized))
      normalized
      (compiler-load-normalize-path
        (compiler-load-join-root-path (string.copy cwd) normalized)))))

(define (compiler-load-canonical-path [path : (& str)]) : String
  (compiler-load-canonical-path-at
    (& compiler-load-active-session-state.invocation-paths.cwd)
    path))

(define (compiler-load-dependency-catalog-slot-for-provenance-id
  [state : (& CompilerLoadSessionState)]
  [provenance-id : i64]) : i64
  (compiler-load-dependency-catalog-handle-slot-for-provenance-id
    (compiler-load-session-state-dependency-catalog-handle state)
    provenance-id))

(define (compiler-load-dependency-catalog-handle-slot-for-provenance-path
  [handle : CompilerLoadDependencyCatalogHandle]
  [provenance-path : (& str)]) : i64
  (if (compiler-load-synthetic-provenance-path? provenance-path)
    -1
    (let
      [path : String (compiler-load-canonical-path provenance-path)]
      [items : CompilerLoadDependencyCatalogList
        (compiler-load-dependency-catalog-handle-items handle)]
      [best : i64 -1]
      [best-len : i64 -1]
      (for [index (iterator.range 0 items.len)]
        (let
          [entry : (& items CompilerLoadDependencyCatalogEntry)
            (& (array-ref items.slots index))]
          [root : String entry.key.canonical-root]
          [root-len : i64 (string.string-length root)]
          (when
            (and
              (> root-len best-len)
              (or
                (string.eq path root)
                (compiler-load-path-under-root? path root)))
            (set! best index)
            (set! best-len root-len))))
      best)))

(define (compiler-load-dependency-catalog-handle-slot-for-provenance-id
  [handle : CompilerLoadDependencyCatalogHandle]
  [provenance-id : i64]) : i64
  (if (< provenance-id 0)
    -1
    (compiler-load-dependency-catalog-handle-slot-for-provenance-path
      handle
      (& (ci.intern-str provenance-id)))))

(define (compiler-load-dependency-catalog-lookup-macro
  [state : (& CompilerLoadSessionState)]
  [slot : i64]
  [identity : (& str)]) : CompilerLoadDependencyCatalogLookup
  (compiler-load-dependency-catalog-handle-lookup-macro
    (compiler-load-session-state-dependency-catalog-handle state)
    slot
    identity))

(define (compiler-load-dependency-catalog-handle-lookup-macro
  [handle : CompilerLoadDependencyCatalogHandle]
  [slot : i64]
  [identity : (& str)]) : CompilerLoadDependencyCatalogLookup
  (let
    [items : CompilerLoadDependencyCatalogList
      (compiler-load-dependency-catalog-handle-items handle)]
    (if (or (< slot 0) (>= slot items.len))
      NoCatalog
      (let
        [entry : CompilerLoadDependencyCatalogEntry
          (owned_view.compiler-owned-array-element-shared-view items.slots slot)]
        (match entry.status
          [(Unavailable failure) (Unavailable failure)]
          [(TrustedMetadataOnly) MetadataOnly]
          [(TrustedCode loaded)
            (let
              [generation : i64
                (compiler-load-dependency-catalog-handle-generation handle)]
              [package-name-id : i64
                (ci.intern
                  (owned_view.compiler-owned-shared-view entry.key.package-name))]
              [package-version-id : i64
                (ci.intern
                  (owned_view.compiler-owned-shared-view
                    entry.key.package-version))]
              [artifact-path-id : i64
                (ci.intern
                  (owned_view.compiler-owned-shared-view
                    entry.key.artifact-path))]
              (match (tlci_loader_support.tlci-loader-resolve-macro-entry
                (& loaded)
                identity)
                [(Resolved resolved)
                  (Resolved
                    (CompilerLoadDependencyCatalogCapability
                      handle
                      slot
                      entry.key
                      generation
                      package-name-id
                      package-version-id
                      artifact-path-id
                      entry.catalog-sha256
                      resolved))]
                [(Shell resolved)
                  (Shell
                    (CompilerLoadDependencyCatalogCapability
                      handle
                      slot
                      entry.key
                      generation
                      package-name-id
                      package-version-id
                      artifact-path-id
                      entry.catalog-sha256
                      resolved))]
                [(Missing) Missing]
                [(Err message) (Unavailable (MappingFailure message))]))])))))

(define (compiler-load-dependency-catalog-capability-error
  [capability : (& CompilerLoadDependencyCatalogCapability)]
  [identity : String]
  [message : String])
  (:cold) : String
  (str_cat.str-cat
    "dependency tlci: package "
    (ci.intern-str capability.package-name-id)
    "@"
    (ci.intern-str capability.package-version-id)
    ", image "
    (ci.intern-str capability.artifact-path-id)
    ", macro "
    identity
    ": "
    message))

(define (compiler-load-dependency-catalog-capability-current?
  [capability : CompilerLoadDependencyCatalogCapability]) : bool
  (if (not
    (=
      (compiler-load-dependency-catalog-handle-generation capability.handle)
      capability.registry-generation))
    false
    (let
      [items : CompilerLoadDependencyCatalogList
        (compiler-load-dependency-catalog-handle-items capability.handle)]
      (and
        (>= capability.slot 0)
        (< capability.slot items.len)
        (let
          [entry : (& items CompilerLoadDependencyCatalogEntry)
            (& (array-ref items.slots capability.slot))]
          (compiler-load-dependency-catalog-key-eq?
            entry.key
            (& capability.key)))))))

;; Revalidate the complete registry capability immediately before entering
;; mapped code. No loaded-image value crosses this API boundary.
(define (compiler-load-dependency-catalog-capability-dispatch
  [capability : CompilerLoadDependencyCatalogCapability]
  [identity : String]
  [session-cookie : i64]) : tlci_loader_support.ResultTlciMacroDispatch
  (if (not
    (compiler-load-dependency-catalog-capability-current?
      (compiler-load-global-shared-view capability)))
    (Err
      (compiler-load-dependency-catalog-capability-error
        (& capability)
        identity
        "selected catalog capability is stale"))
    (let
      [items : CompilerLoadDependencyCatalogList
        (compiler-load-dependency-catalog-handle-items capability.handle)]
      [entry : (& items CompilerLoadDependencyCatalogEntry)
        (& (array-ref items.slots capability.slot))]
      (match entry.status
        [(TrustedCode loaded)
          (match (tlci_loader_support.tlci-loader-dispatch-resolved-macro
            (& loaded)
            capability.resolved
            session-cookie
            (& (__tl_make-array i64 0))
            0)
            [(Ok dispatch) (Ok dispatch)]
            [(Err message)
              (Err
                (compiler-load-dependency-catalog-capability-error
                  (& capability)
                  identity
                  message))])]
        [_
          (Err
            (compiler-load-dependency-catalog-capability-error
              (& capability)
              identity
              "selected catalog is no longer executable"))]))))

(define (compiler-load-dependency-catalog-capability-mark-shell!
  [capability : CompilerLoadDependencyCatalogCapability]
  [identity : String]) : tlci_loader_support.ResultTlciLoaderUnit
  (if (not
    (compiler-load-dependency-catalog-capability-current?
      (compiler-load-global-shared-view capability)))
    (Err
      (compiler-load-dependency-catalog-capability-error
        (& capability)
        identity
        "selected catalog capability is stale"))
    (let
      [items : CompilerLoadDependencyCatalogList
        (compiler-load-dependency-catalog-handle-items capability.handle)]
      [entry : (& items CompilerLoadDependencyCatalogEntry)
        (& (array-ref items.slots capability.slot))]
      (match entry.status
        [(TrustedCode loaded)
          (match (tlci_loader_support.tlci-loader-mark-macro-entry-shell!
            (& loaded)
            capability.resolved)
            [(Ok) Ok]
            [(Err message)
              (Err
                (compiler-load-dependency-catalog-capability-error
                  (& capability)
                  identity
                  message))])]
        [_
          (Err
            (compiler-load-dependency-catalog-capability-error
              (& capability)
              identity
              "selected catalog is no longer executable"))]))))

(define (compiler-load-dependency-catalog-admitted-image
  [state : (& state CompilerLoadSessionState)]
  [slot : i64]) : CompilerLoadDependencyCatalogAdmittedImage
  (let
    [items : (& state CompilerLoadDependencyCatalogList)
      (& (array-ref state.dependency-catalog.entries 0))]
    (if (or (< slot 0) (>= slot items.len))
      NoCatalog
      (let
        [entry : CompilerLoadDependencyCatalogEntry
          (owned_view.compiler-owned-array-element-shared-view items.slots slot)]
        (match entry.status
          [(Unavailable failure) (Unavailable failure)]
          [(TrustedMetadataOnly)
            (match entry.image
              [(Some image) (TrustedMetadataOnly image)]
              [(None)
                (Unavailable
                  (Malformed
                    "dependency catalog: trusted metadata entry has no image"))])]
          [(TrustedCode loaded)
            (match entry.image
              [(Some image) (TrustedCode image loaded)]
              [(None)
                (Unavailable
                  (Malformed
                    "dependency catalog: trusted code entry has no image"))])])))))

(define (compiler-load-copy-spmd-specializations
  [source : (& tlci.TlciSpmdSpecializations)]) : tlci.TlciSpmdSpecializations
  (let
    [count : i64 (tlci.tlci-spmd-specializations-len source)]
    [out : tlci.TlciSpmdSpecializations
      (tlci.tlci-spmd-specializations-with-capacity count)]
    (for [index (iterator.range 0 count)]
      (let
        [item : tlci.TlciSpmdSpecialization
          (tlci.tlci-spmd-specializations-ref source index)]
        (tlci.tlci-spmd-specializations-push!
          (&mut out)
          (&
            (tlci.TlciSpmdSpecialization
              (string.copy (& item.abi))
              (string.copy (& item.backend))
              item.lanes
              (string.copy (& item.args))
              (string.copy (& item.result))
              item.index-param
              (string.copy (& item.symbol)))))))
    out))

(define (compiler-load-copy-spmd-callables
  [source : (& source tlci.TlciSpmdCallables)]) : tlci.TlciSpmdCallables
  (let
    [count : i64 (tlci.tlci-spmd-callables-len source)]
    [out : tlci.TlciSpmdCallables
      (tlci.tlci-spmd-callables-with-capacity count)]
    (for [index (iterator.range 0 count)]
      (let
        [item : tlci.TlciSpmdCallable
          (tlci.tlci-spmd-callables-ref source index)]
        (tlci.tlci-spmd-callables-push!
          (&mut out)
          (&
            (tlci.TlciSpmdCallable
              (string.copy (& item.name))
              (string.copy (& item.signature))
              (compiler-load-copy-spmd-specializations (& item.specializations)))))))
    out))

(define (compiler-load-session-state-structural-session
  [state : (& state CompilerLoadSessionState)]) : cis.InternStructuralSessionHandle
  (if (array-ref state.intern-state-ready 0)
    (let
      [intern-state : (& state ci.InternCompatState)
        (& (array-ref state.intern-state 0))]
      (cis.intern-structural-session-handle-from-source-names
        (ci.intern-source-name-session-handle-from-state intern-state)))
    (cis.InternStructuralSessionHandle 0)))

(define (compiler-load-dependency-catalog-observe
  [state : (& state CompilerLoadSessionState)]) : CompilerLoadDependencyCatalogObservation
  (let
    [state : CompilerLoadSessionState
      (owned_view.compiler-owned-reference-shared-view state)]
    [registry : CompilerLoadDependencyCatalogRegistry
      (compiler-load-session-state-dependency-catalog
        (owned_view.compiler-owned-shared-view state))]
    [items : (& registry CompilerLoadDependencyCatalogList)
      (& (array-ref registry.entries 0))]
    [unavailable : i64 0]
    [metadata-only : i64 0]
    [trusted-code : i64 0]
    [code-bytes : i64 0]
    [fixup-bytes : i64 0]
    [entry-bytes : i64 0]
    [import-bytes : i64 0]
    (for [index (iterator.range 0 items.len)]
      (match (compiler-load-dependency-catalog-admitted-image state index)
        [(NoCatalog) unit]
        [(Unavailable _) (+= unavailable 1)]
        [(TrustedMetadataOnly image)
          (+= metadata-only 1)
          (+= code-bytes (array-length image.code))
          (+= fixup-bytes (array-length image.fixups))
          (+= entry-bytes (array-length image.entries))
          (+= import-bytes (array-length image.imports))]
        [(TrustedCode image _)
          (+= trusted-code 1)
          (+= code-bytes (array-length image.code))
          (+= fixup-bytes (array-length image.fixups))
          (+= entry-bytes (array-length image.entries))
          (+= import-bytes (array-length image.imports))]))
    (let
      [tli-addr : i64 (array-ref state.tli-catalog-ptr 0)]
      [tli-active : bool
        (or
          (!= tli-addr 0)
          (and
            (>= (array-length state.tli-catalog-ptr) 6)
            (!= (array-ref state.tli-catalog-ptr 1) 0)))]
      [tli-pkg-bundles : i64
        (if (and (= tli-addr 0) (>= (array-length state.tli-catalog-ptr) 6))
          (array-ref state.tli-catalog-ptr 2)
          0)]
      [tli-hydrated-pkg-bundles : i64
        (if (and (= tli-addr 0) (>= (array-length state.tli-catalog-ptr) 6))
          (array-ref state.tli-catalog-ptr 3)
          0)]
      [tli-hydrated-modules : i64
        (if (and (= tli-addr 0) (>= (array-length state.tli-catalog-ptr) 6))
          (array-ref state.tli-catalog-ptr 4)
          0)]
      [tli-pkg-hits : i64
        (if (and (= tli-addr 0) (>= (array-length state.tli-catalog-ptr) 6))
          (array-ref state.tli-catalog-ptr 5)
          0)]
      (when
        (!= tli-addr 0)
        (unsafe
          (let
            [holder : CompilerLoadTliCatalogBox
              (ptr-read
                (int->ptr
                  (cast tli-addr : u64)
                  : (Ptr CompilerLoadTliCatalogBox)))]
            [total-bundles : i64
              (tli_hydrate.tli-multi-bundle-count (& holder.multi))]
            (set!
              tli-pkg-bundles
              (if holder.multi.has-stdlib-bundle
                (- total-bundles 1)
                total-bundles))
            (set!
              tli-hydrated-pkg-bundles
              (tli_hydrate.tli-multi-hydrated-package-bundle-count
                (& holder.multi)))
            (set! tli-hydrated-modules holder.facts.hydrated-module-count)
            (set! tli-pkg-hits holder.package-tli-hits))))
      (CompilerLoadDependencyCatalogObservation
        items.len
        (array-ref registry.generation 0)
        unavailable
        metadata-only
        trusted-code
        code-bytes
        fixup-bytes
        entry-bytes
        import-bytes
        tli-active
        tli-pkg-bundles
        tli-hydrated-pkg-bundles
        tli-hydrated-modules
        tli-pkg-hits
        (compiler-load-session-state-dependency-tlci-force-source? (& state))))))

;; Environment, cwd and argv as the process saw them at startup. Probing them
;; walks native-tool bindings, so the startup sessions and the compile command
;; share this one snapshot instead of each probing again.
(define compiler-load-process-invocation-paths : cli_option.CompilerInvocationPaths
  (cli_option.compiler-invocation-paths))
(define compiler-load-default-session-state : (__tl_dyn-array
    CompilerLoadSessionState)
  (__tl_make-array
    (compiler-load-session-state-new-with-paths
      true
      (& compiler-load-process-invocation-paths))))

;; Install the process-lifetime compatibility default session. Only this module
;; writes its globals; test harnesses swap the default through this function.
(define (compiler-load-default-session-state-set!
  [state : CompilerLoadSessionState]) : unit
  (set! (array-ref compiler-load-default-session-state 0) state))

;; Serial/test compatibility selector. Production call sites are migrated to
;; explicit state APIs incrementally; do not add new compile-job dependencies.
(define compiler-load-active-session-state : CompilerLoadSessionState
  (compiler-load-session-state-new-with-paths
    true
    (& compiler-load-process-invocation-paths)))

;; Serial compatibility adapters intentionally share this process-lifetime
;; state through a visibly unsafe shallow read.
(define (compiler-load-invocation-extra-tli-candidates?) : bool
  (and
    compiler-load-active-session-state.invocation-paths.extra-tli-select-cfg
    (not
      (svec.is-empty?
        (& compiler-load-active-session-state.invocation-paths.extra-tli-paths)))))

(define (compiler-load-invocation-cwd) : String
  (string.copy (& compiler-load-active-session-state.invocation-paths.cwd)))

(define (compiler-load-native-bindings [target : target_cfg.CompilerTargetCfg]) : native_tools.SourceToolBindings
  (native_tools.bindings
    (& compiler-load-active-session-state.invocation-paths.native-tools)
    target))

(define (compiler-load-invocation-git) : String
  (string.copy
    (& compiler-load-active-session-state.invocation-paths.native-tools.git)))

(define (compiler-load-active-invocation-paths) : cli_option.CompilerInvocationPaths
  (cli_option.clone-compiler-invocation-paths
    (& compiler-load-active-session-state.invocation-paths)))

(define (compiler-load-invocation-temp-root) : String
  (string.copy
    (& compiler-load-active-session-state.invocation-paths.temp-root)))

(define (compiler-load-invocation-debug-info?) : bool
  compiler-load-active-session-state.invocation-paths.debug-info)

(define (compiler-load-invocation-debug-path-remap) : String
  (string.copy
    (& compiler-load-active-session-state.invocation-paths.debug-path-remap)))

(define (compiler-load-active-session-state-shared-view) : CompilerLoadSessionState
  (unsafe
    (ptr-read (ptr-addr-of compiler-load-active-session-state))))

(define (compiler-load-session-state-shared-view
  [state : (& state CompilerLoadSessionState)]) : CompilerLoadSessionState
  (unsafe
    (ptr-read (int->ptr state.shared-address : (Ptr CompilerLoadSessionState)))))

;; Serial/test compatibility accessor. Production jobs pass their owned state
;; directly; adapters that cannot yet own a job context use this accessor so
;; stateful compiler modules do not depend on the selector variable itself.
(define (compiler-load-serial-test-session-state) : CompilerLoadSessionState
  (compiler-load-active-session-state-shared-view))

;; Source provider (#7455). Installing one makes every source read of the
;; session answer admitted overlay entries from the overlay and record each
;; consumed source in the provider's ledger; finishing hands the ledger back.
(define (compiler-load-session-state-source-provider
  [state : (& state CompilerLoadSessionState)]) : CompilerLoadSourceProvider
  (compiler-load-global-array-element-shared-view state.source-provider 0))

(define (compiler-load-session-state-source-provider-active?
  [state : (& state CompilerLoadSessionState)]) : bool
  (let
    [provider : CompilerLoadSourceProvider
      (compiler-load-session-state-source-provider state)]
    provider.active))

;; Start answering `state`'s source reads from `overlay`. The ledger allocates
;; in the caller's current arena, which must outlive the provider.
(define (compiler-load-session-state-source-provider-install!
  [state : (&mut CompilerLoadSessionState)]
  [overlay : source_overlay.CompilerSourceOverlay]) : unit
  (let
    [ledger : source_overlay.CompilerSourceLedger
      (source_overlay.compiler-source-ledger-new overlay.limits)]
    (set!
      (array-ref state.source-provider 0)
      (CompilerLoadSourceProvider true overlay ledger (arena.tl_arena_current)))))

;; Stop the provider and return its ledger.
(define (compiler-load-session-state-source-provider-finish!
  [state : (&mut CompilerLoadSessionState)]) : source_overlay.CompilerSourceLedger
  (let
    [provider : CompilerLoadSourceProvider
      (compiler-load-session-state-source-provider state)]
    (in-arena
      (unsafe
        (arena.from-raw-handle state.owner-arena))
      (set!
        (array-ref state.source-provider 0)
        (compiler-load-source-provider-inactive)))
    provider.ledger))

;; Record one consumed source whose content identity is already known.
(define (compiler-load-session-state-source-record!
  [state : (& CompilerLoadSessionState)]
  [class : source_overlay.CompilerSourceClass]
  [canonical : (& canonical str)]
  [path : (& path str)]
  [content : (& source_overlay.CompilerSourceContent)]) : unit
  (let
    [provider : CompilerLoadSourceProvider
      (compiler-load-session-state-source-provider state)]
    (if provider.active
      (in-arena
        (unsafe
          (arena.from-raw-handle provider.owner-arena))
        (source_overlay.compiler-source-ledger-record!
          (&mut provider.ledger)
          class
          canonical
          path
          (source_overlay.compiler-source-content-copy content))
        (owned_view.compiler-owned-cell-set! state.source-provider 0 provider))
      unit)))

;; Record `text` as consumed from `path` under `class` and `canonical`.
(define (compiler-load-session-state-source-note!
  [state : (& CompilerLoadSessionState)]
  [class : source_overlay.CompilerSourceClass]
  [canonical : (& canonical str)]
  [path : (& path str)]
  [text : (& text str)]) : unit
  (let
    [provider : CompilerLoadSourceProvider
      (compiler-load-session-state-source-provider state)]
    (if provider.active
      (in-arena
        (unsafe
          (arena.from-raw-handle provider.owner-arena))
        (source_overlay.compiler-source-ledger-record-text!
          (&mut provider.ledger)
          class
          canonical
          path
          text)
        (owned_view.compiler-owned-cell-set! state.source-provider 0 provider))
      unit)))

(define (compiler-load-source-provider-canonical-path
  [provider : (& provider CompilerLoadSourceProvider)]
  [path : (& path str)]) : String
  (source_overlay.compiler-source-canonical-path (& provider.overlay.cwd) path))

(define (compiler-load-fetched-source-index
  [paths : (& paths cli_option.CompilerInvocationPaths)]
  [canonical : (& str)])
  (:cold) : i64
  (for [i (iterator.range 0 paths.fetched-sources.indexes.len)]
    (when
      (source_overlay.compiler-source-path-under?
        (& (array-ref paths.fetched-sources.indexes.slots i).root)
        canonical)
      (return i)))
  -1)

(define (compiler-load-fetched-index-member
  [index : (& package_cache_core.PackageSourceIndex)]
  [canonical : (& str)])
  (:cold) : package_cache_core.PackageSourceMembership
  (let
    [length (string.string-length canonical)]
    [start (+ (string.string-length (& index.root)) 1)]
    (if (> start length)
      Untracked
      (package_cache_core.package-source-index-member
        index
        (string.substring-view canonical start (- length start))))))

(define (compiler-load-fetched-source
  [paths : (& paths cli_option.CompilerInvocationPaths)]
  [path : (& str)])
  (:cold) : package_cache_core.PackageSourceMembership
  (when (= paths.fetched-sources.indexes.len 0) (return OutsideCheckout))
  (let
    [canonical
      (source_overlay.compiler-source-canonical-path (& paths.cwd) path)]
    [index (compiler-load-fetched-source-index paths (& canonical))]
    (if (< index 0)
      OutsideCheckout
      (compiler-load-fetched-index-member
        (& (array-ref paths.fetched-sources.indexes.slots index))
        (& canonical)))))

(define (compiler-load-expected-source-blob
  [state : (& CompilerLoadSessionState)]
  [path : (& str)]) : io.ResultIoString
  (match (compiler-load-fetched-source (& state.invocation-paths) path)
    [(OutsideCheckout) (OkIoString "")]
    [(Tracked id) (OkIoString id)]
    [(Untracked) (ErrIoString (IoInvalidPath (string.copy path)))]))

(define (compiler-load-check-source-blob
  [id : (& str)]
  [path : (& str)]
  [text : String]) : io.ResultIoString
  (if (or
    (= (string.string-length id) 0)
    (package_cache_core.package-source-blob-matches? id (& text)))
    (OkIoString text)
    (ErrIoString (IoInvalidPath (string.copy path)))))

;; Disk-only source consumers, including hydrated macro fallback, use the same
;; admission as the loader. Generated compiler artifacts have their own readers.
(define (compiler-load-checked-disk-source
  [expected : io.ResultIoString]
  [path : (& str)]) : io.ResultIoString
  (let
    [id (try expected)]
    (compiler-load-check-source-blob
      (& id)
      path
      (try (compiler-load-try-read-disk-text path)))))

(define (compiler-load-try-read-file-text [path : (& str)]) : io.ResultIoString
  (compiler-load-checked-disk-source
    (compiler-load-expected-source-blob
      (& compiler-load-active-session-state)
      path)
    path))

;; Optional preflight tolerates unavailable local files. A fetched source is
;; required to produce the bytes bound to its inventory entry.
(define (compiler-load-try-read-optional-file-text [path : (& str)])
  (:cold) : io.ResultIoString
  (let
    [id
      (try
        (compiler-load-expected-source-blob
          (& compiler-load-active-session-state)
          path))]
    (if (= (string.string-length (& id)) 0)
      (match (compiler-load-try-read-disk-text path)
        [(OkIoString text) (OkIoString text)]
        [(ErrIoString _) (OkIoString "")])
      (compiler-load-checked-disk-source (OkIoString id) path))))

(define (compiler-load-session-state-selected-source
  [state : (& CompilerLoadSessionState)]
  [path : (& path str)]) : io.ResultIoString
  (let
    [provider : CompilerLoadSourceProvider
      (compiler-load-session-state-source-provider state)]
    (if (not provider.active)
      (compiler-load-try-read-disk-text path)
      (let
        [canonical : String
          (compiler-load-source-provider-canonical-path (& provider) path)]
        [index : i64
          (source_overlay.compiler-source-overlay-find
            (& provider.overlay)
            (& canonical))]
        (if (< index 0)
          (let
            [text (try (compiler-load-try-read-disk-text path))]
            (compiler-load-session-state-source-note!
              state
              (Disk)
              (& canonical)
              path
              (& text))
            (OkIoString text))
          (begin
            (compiler-load-session-state-source-record!
              state
              (Overlay)
              (& canonical)
              path
              (&
                (source_overlay.compiler-source-overlay-entry-content
                  (& provider.overlay)
                  index)))
            (OkIoString
              (source_overlay.compiler-source-overlay-entry-bytes
                (& provider.overlay)
                index))))))))

(define (compiler-load-session-state-read-source-with-blob
  [state : (& CompilerLoadSessionState)]
  [path : (& str)]
  [id : (& str)]) : io.ResultIoString
  (compiler-load-check-source-blob
    id
    path
    (try (compiler-load-session-state-selected-source state path))))

(define (compiler-load-session-state-try-read-source-text
  [state : (& CompilerLoadSessionState)]
  [path : (& str)]) : io.ResultIoString
  (let
    [id (try (compiler-load-expected-source-blob state path))]
    (compiler-load-session-state-read-source-with-blob state path (& id))))

;; Read the source text that will be parsed for PATH without recording an
;; overlay-ledger read, so equivalence checks see active overlays too (#11186).
(define (compiler-load-session-state-peek-source-text
  [state : (& CompilerLoadSessionState)]
  [path : (& str)]) : io.ResultIoString
  (let
    [provider : CompilerLoadSourceProvider
      (compiler-load-session-state-source-provider state)]
    (if (not provider.active)
      (compiler-load-checked-disk-source
        (compiler-load-expected-source-blob state path)
        path)
      (let
        [canonical : String
          (compiler-load-source-provider-canonical-path (& provider) path)]
        [index : i64
          (source_overlay.compiler-source-overlay-find
            (& provider.overlay)
            (& canonical))]
        (if (< index 0)
          (compiler-load-checked-disk-source
            (compiler-load-expected-source-blob state path)
            path)
          (let
            [id (try (compiler-load-expected-source-blob state path))]
            (compiler-load-check-source-blob
              (& id)
              path
              (source_overlay.compiler-source-overlay-entry-bytes
                (& provider.overlay)
                index))))))))

(define (compiler-load-require-source-text [result : io.ResultIoString]) : String
  (match result
    [(OkIoString text) text]
    [(ErrIoString _) (io.panic "tl: read-file failed\n")]))

(define (compiler-load-session-state-read-source-text
  [state : CompilerLoadSessionState]
  [path : (& path str)]) : String
  (compiler-load-require-source-text
    (compiler-load-session-state-try-read-source-text (& state) path)))

(define (compiler-load-session-source-provider-active?) : bool
  (compiler-load-session-state-source-provider-active?
    (& compiler-load-active-session-state)))

(define (compiler-load-session-try-read-source-text [path : (& str)]) : io.ResultIoString
  (compiler-load-session-state-try-read-source-text
    (& (compiler-load-active-session-state-shared-view))
    path))

(define (compiler-load-session-read-source-text [path : (& path str)]) : String
  (compiler-load-require-source-text
    (compiler-load-session-try-read-source-text path)))

;; Record a disk input in the active provider. Manifests and hydrated macro
;; sources require source admission. A generated TLCI image has its own checks.
(define (compiler-load-session-try-read-input-text
  [path : (& path str)]
  [source-input : bool]) : io.ResultIoString
  (compiler-load-note-input-text
    path
    (if source-input
      (compiler-load-try-read-file-text path)
      (compiler-load-try-read-disk-text path))))

(define (compiler-load-note-input-text
  [path : (& str)]
  [result : io.ResultIoString]) : io.ResultIoString
  (let
    [text (try result)]
    [provider : CompilerLoadSourceProvider
      (compiler-load-session-state-source-provider
        (& compiler-load-active-session-state))]
    (if provider.active
      (let
        [canonical : String
          (compiler-load-source-provider-canonical-path (& provider) path)]
        (compiler-load-session-state-source-note!
          (& compiler-load-active-session-state)
          (Disk)
          (& canonical)
          path
          (& text)))
      unit)
    (OkIoString text)))

;; Record an embedded stdlib source the session parsed. Embedded sources are no
;; file, so their identity is `embedded:` and the stdlib path.
(define (compiler-load-session-state-note-embedded-source!
  [state : (& CompilerLoadSessionState)]
  [path : (& path str)]
  [text : (& text str)]) : unit
  (if (compiler-load-session-state-source-provider-active? state)
    (let
      [canonical : String (str_cat.str-cat "embedded:" (string.copy path))]
      (compiler-load-session-state-source-note!
        state
        (Embedded)
        (& canonical)
        path
        text))
    unit))

;; Record the embedded stdlib source for `path` when a provider is active.
(define (compiler-load-session-state-note-embedded-path!
  [state : (& CompilerLoadSessionState)]
  [path : (& path str)]) : unit
  (if (compiler-load-session-state-source-provider-active? state)
    (match (compiler-load-embedded-stdlib-source-for-path
      (& (string.copy path)))
      [(CompilerEmbeddedStdlibSomeSource text)
        (compiler-load-session-state-note-embedded-source! state path (& text))]
      [(CompilerEmbeddedStdlibNoSource) unit])
    unit))

(define (compiler-load-session-state-standalone-reset-safe?
  [state : (& CompilerLoadSessionState)]) : bool
  (compiler-load-session-state-bool-cell-get state.standalone-reset-safe))

;; Resetting compiler entries own the compatibility default session. Running
;; one while a driver-owned session is selected would invalidate the driver's
;; intern-id keyed caches and floors behind its back.
(define (compiler-load-active-session-live?) : bool
  (not
    (compiler-load-session-state-standalone-reset-safe?
      (& compiler-load-active-session-state))))

;; Global compatibility entry points must not retain a state-owned session
;; after its driver arena is retired. Stateful driver paths install their own
;; session explicitly; legacy resets return to this process-lifetime owner.
(define (compiler-load-default-session-use!) : unit
  (set!
    compiler-load-active-session-state
    (compiler-load-global-array-element-shared-view
      compiler-load-default-session-state
      0)))

(define (compiler-load-session-state-cache-enabled?
  [state : (& state CompilerLoadSessionState)]) : bool
  (compiler-load-session-state-bool-cell-get state.cache-enabled))

(define (compiler-load-session-state-program-cache-set-enabled-cell!
  [state : CompilerLoadSessionState]
  [enabled : bool]) : unit
  (compiler-load-session-state-bool-cell-set!
    state.program-cache-enabled
    enabled))

(define (compiler-load-session-state-program-cache-fill!
  [state : (& state CompilerLoadSessionState)]
  [index : i64]) : unit
  (unless
    (>= index compiler-load-program-cache-capacity)
    (owned_view.compiler-owned-cell-set!
      state.program-cache
      index
      (CompilerLoadProgramCacheEmpty))
    (compiler-load-session-state-program-cache-fill! state (+ index 1))))

(define (compiler-load-session-state-program-cache-stats-reset!
  [state : CompilerLoadSessionState]) : unit
  (set! (array-ref state.program-cache-hit-count 0) 0)
  (set! (array-ref state.program-cache-miss-count 0) 0)
  (set! (array-ref state.program-cache-store-count 0) 0))

(define (compiler-load-session-state-program-cache-clear!
  [state : CompilerLoadSessionState]) : unit
  (compiler-load-session-state-program-cache-fill! state 0)
  (set! (array-ref state.program-cache-ready 0) true)
  (compiler-load-session-state-program-admission-clear! (&mut state))
  (compiler-load-session-state-program-cache-stats-reset! state))

(define (compiler-load-program-cache-clear!) : unit
  (compiler-load-session-state-program-cache-clear!
    (compiler-load-active-session-state-shared-view)))

(define (compiler-load-session-state-program-cache-ensure!
  [state : (& CompilerLoadSessionState)]) : unit
  (if (array-ref state.program-cache-ready 0)
    unit
    (compiler-load-session-state-program-cache-clear!
      (owned_view.compiler-owned-reference-shared-view state))))

(define (compiler-load-session-state-program-cache-note-hit!
  [state : (& CompilerLoadSessionState)]) : unit
  (owned_view.compiler-owned-cell-set!
    state.program-cache-hit-count
    0
    (+ (compiler-load-session-state-program-cache-hit-count-value state) 1)))

(define (compiler-load-program-cache-note-hit!) : unit
  (compiler-load-session-state-program-cache-note-hit!
    (& compiler-load-active-session-state)))

(define (compiler-load-session-state-program-cache-note-miss!
  [state : (& CompilerLoadSessionState)]) : unit
  (owned_view.compiler-owned-cell-set!
    state.program-cache-miss-count
    0
    (+ (compiler-load-session-state-program-cache-miss-count-value state) 1)))

(define (compiler-load-program-cache-note-miss!) : unit
  (compiler-load-session-state-program-cache-note-miss!
    (& compiler-load-active-session-state)))

(define (compiler-load-session-state-program-cache-note-store!
  [state : (& CompilerLoadSessionState)]) : unit
  (owned_view.compiler-owned-cell-set!
    state.program-cache-store-count
    0
    (+ (compiler-load-session-state-program-cache-store-count-value state) 1)))

(define (compiler-load-session-state-program-cache-hit-count-value
  [state : (& state CompilerLoadSessionState)]) : i64
  (array-ref state.program-cache-hit-count 0))

(define (compiler-load-session-state-program-cache-miss-count-value
  [state : (& state CompilerLoadSessionState)]) : i64
  (array-ref state.program-cache-miss-count 0))

(define (compiler-load-session-state-program-cache-store-count-value
  [state : (& state CompilerLoadSessionState)]) : i64
  (array-ref state.program-cache-store-count 0))

(define (compiler-load-cfg-key-equal?
  [left : (& left sym_i64_env.SymI64Env)]
  [right : (& right sym_i64_env.SymI64Env)]) : bool
  (match (sym_i64_env.sym-i64-view (sym_i64_env.sym-i64-shared-view left))
    [(SymI64ViewNil)
      (match (sym_i64_env.sym-i64-view (sym_i64_env.sym-i64-shared-view right))
        [(SymI64ViewNil) true]
        [(SymI64ViewBind _ _ _) false])]
    [(SymI64ViewBind left-key left-value left-rest)
      (match (sym_i64_env.sym-i64-view (sym_i64_env.sym-i64-shared-view right))
        [(SymI64ViewNil) false]
        [(SymI64ViewBind right-key right-value right-rest)
          (and
            (= left-key right-key)
            (= left-value right-value)
            (compiler-load-cfg-key-equal? left-rest right-rest))])]))

(define (compiler-load-program-source-kind-equal?
  [left : CompilerLoadProgramSourceKind]
  [right : CompilerLoadProgramSourceKind]) : bool
  (match left
    [(CompilerLoadProgramFile)
      (match right
        [(CompilerLoadProgramFile) true]
        [(CompilerLoadProgramEmbedded) false])]
    [(CompilerLoadProgramEmbedded)
      (match right
        [(CompilerLoadProgramFile) false]
        [(CompilerLoadProgramEmbedded) true])]))

(define (clone-compiler-load-program-source-kind
  [kind : (& CompilerLoadProgramSourceKind)]) : CompilerLoadProgramSourceKind
  (match kind
    [(CompilerLoadProgramFile) CompilerLoadProgramFile]
    [(CompilerLoadProgramEmbedded) CompilerLoadProgramEmbedded]))

(define (compiler-load-program-cache-key-equal?
  [left : (& left CompilerLoadProgramCacheKey)]
  [right : (& right CompilerLoadProgramCacheKey)]) : bool
  (and
    (compiler-load-program-source-kind-equal?
      (clone-compiler-load-program-source-kind (& left.kind))
      (clone-compiler-load-program-source-kind (& right.kind)))
    (= left.path-id right.path-id)
    (compiler-load-cfg-key-equal? left.cfgs right.cfgs)))

(define (compiler-load-cfg-key-copy [cfgs : sym_i64_env.SymI64Env]) : sym_i64_env.SymI64Env
  (match (sym_i64_env.sym-i64-view cfgs)
    [(SymI64ViewNil) (sym_i64_env.sym-i64-empty)]
    [(SymI64ViewBind key value rest)
      (sym_i64_env.sym-i64-bind-id (compiler-load-cfg-key-copy rest) key value)]))

(define (compiler-load-program-cache-key-copy
  [key : (& key CompilerLoadProgramCacheKey)]) : CompilerLoadProgramCacheKey
  (CompilerLoadProgramCacheKey
    (clone-compiler-load-program-source-kind (& key.kind))
    key.path-id
    (compiler-load-cfg-key-copy (sym_i64_env.sym-i64-shared-view (& key.cfgs)))))

(define (compiler-load-session-state-program-cache-lookup-from
  [state : (& CompilerLoadSessionState)]
  [key : (& key CompilerLoadProgramCacheKey)]) : CompilerLoadProgramCacheLookup
  (for [index (iterator.range 0 compiler-load-program-cache-capacity)]
    (match (& (array-ref state.program-cache index))
      [(CompilerLoadProgramCacheEmpty) (break)]
      [(CompilerLoadProgramCacheFull slot-key program)
        (when
          (compiler-load-program-cache-key-equal? (& slot-key) key)
          (return (CompilerLoadProgramCacheHit (ast.clone-ast-program program))))]))
  (CompilerLoadProgramCacheMiss))

(define (compiler-load-session-state-program-cache-lookup
  [state : (& CompilerLoadSessionState)]
  [key : (& key CompilerLoadProgramCacheKey)]) : CompilerLoadProgramCacheLookup
  (compiler-load-session-state-program-cache-ensure! state)
  (compiler-load-session-state-program-cache-lookup-from state key))

(define (compiler-load-program-cache-lookup
  [key : (& key CompilerLoadProgramCacheKey)]) : CompilerLoadProgramCacheLookup
  (compiler-load-session-state-program-cache-lookup
    (& compiler-load-active-session-state)
    key))

(define (compiler-load-session-state-program-cache-store-at
  [state : (& CompilerLoadSessionState)]
  [key : CompilerLoadProgramCacheKey]
  [program : ast.AstProgram]) : bool
  (for [index (iterator.range 0 compiler-load-program-cache-capacity)]
    (let
      [store? : bool
        (match (& (array-ref state.program-cache index))
          [(CompilerLoadProgramCacheEmpty) true]
          [(CompilerLoadProgramCacheFull slot-key _)
            (compiler-load-program-cache-key-equal? (& slot-key) (& key))])]
      (when
        store?
        (owned_view.compiler-owned-cell-set!
          state.program-cache
          index
          (CompilerLoadProgramCacheFull key program))
        (compiler-load-session-state-program-cache-note-store! state)
        (return true))))
  false)

(define (compiler-load-session-state-program-cache-store
  [state : (& CompilerLoadSessionState)]
  [key : CompilerLoadProgramCacheKey]
  [program : (& ast.AstProgram)]) : bool
  (compiler-load-session-state-program-cache-ensure! state)
  (compiler-load-session-state-program-cache-store-at
    state
    key
    (owned_view.compiler-owned-reference-shared-view program)))

(define (compiler-load-program-cache-store
  [key : CompilerLoadProgramCacheKey]
  [program : (& ast.AstProgram)]) : bool
  (compiler-load-session-state-program-cache-store
    (& compiler-load-active-session-state)
    key
    program))

(define (compiler-load-session-state-program-cache-can-store-at
  [state : (& CompilerLoadSessionState)]
  [key : (& key CompilerLoadProgramCacheKey)]) : bool
  (for [index (iterator.range 0 compiler-load-program-cache-capacity)]
    (match (& (array-ref state.program-cache index))
      [(CompilerLoadProgramCacheEmpty) (return true)]
      [(CompilerLoadProgramCacheFull slot-key _)
        (when
          (compiler-load-program-cache-key-equal? (& slot-key) key)
          (return true))]))
  false)

(define (compiler-load-session-state-program-cache-can-store
  [state : (& CompilerLoadSessionState)]
  [key : (& key CompilerLoadProgramCacheKey)]) : bool
  (compiler-load-session-state-program-cache-ensure! state)
  (compiler-load-session-state-program-cache-can-store-at state key))

(define (compiler-load-program-cache-can-store
  [key : (& key CompilerLoadProgramCacheKey)]) : bool
  (compiler-load-session-state-program-cache-can-store
    (& compiler-load-active-session-state)
    key))

(define (compiler-load-parsed-programs-empty) : CompilerLoadParsedPrograms
  (CompilerLoadParsedPrograms
    (__tl_make-array CompilerLoadParsedProgramSlot 0)
    (__tl_make-array bool 0)
    (load_i64_i64_map.new)
    0))

(define (compiler-load-session-state-parsed-programs-clear!
  [state : (& CompilerLoadSessionState)]) : unit
  (let
    [table : CompilerLoadParsedPrograms
      (owned_view.compiler-owned-element-view state.parsed-programs 0)]
    (set! table.len 0)
    (load_i64_i64_map.clear-ref! (&mut table.by-path))
    (owned_view.compiler-owned-cell-set! state.parsed-programs 0 table)))

;; Only a load inside a frame that the session program cache does not serve
;; shares parsed programs; a source provider must see every read.
(define (compiler-load-session-state-parsed-programs-serve?
  [state : (& CompilerLoadSessionState)]
  [cache-current : bool]) : bool
  (and
    (> (array-ref state.surface-summary-load-depth 0) 0)
    (not (compiler-load-session-state-source-provider-active? state))
    (not
      (and
        cache-current
        (compiler-load-session-state-cache-enabled? state)
        (compiler-load-session-state-program-cache-enabled? state)))))

(define (compiler-load-session-state-parsed-program-index
  [state : (& CompilerLoadSessionState)]
  [key : (& key CompilerLoadProgramCacheKey)]
  [pools : ast.AstNodePoolContext]) : i64
  (let
    [table : CompilerLoadParsedPrograms
      (owned_view.compiler-owned-element-view state.parsed-programs 0)]
    (match (load_i64_i64_map.get (& table.by-path) key.path-id)
      [(LookupFound index)
        (match (& (array-ref table.slots index))
          [(CompilerLoadParsedProgram slot-key slot-pool slot-len _)
            (if (and
              (= slot-pool (ast.ast-node-pool-context-base-arena pools))
              (<= slot-len (ast.ast-node-pool-context-expr-len pools))
              (compiler-load-program-cache-key-equal? (& slot-key) key))
              index
              -1)]
          [(CompilerLoadParsedProgramEmpty) -1])]
      [(LookupMissing) -1])))

;; Whether `consumer` keeps the declarations of `program`: a loading frame
;; does unless the module the program names is already loaded.
(define (compiler-load-parsed-program-reader) : CompilerLoadParsedProgramConsumer
  (CompilerLoadParsedProgramConsumer
    false
    ""
    (sym_i64_env.sym-i64-empty)
    ""
    cbi.compiler-builtin-id-fix-empty))

(define (compiler-load-parsed-program-keeps-decls?
  [consumer : (& CompilerLoadParsedProgramConsumer)]
  [program : (& ast.AstProgram)]
  [stdlib-roots : (& svec.Vec)]) : bool
  (if consumer.loads
    (let
      [module-fallback : CompilerLoadModuleFallback
        (compiler-load-module-fallback-from-roots
          (& consumer.path)
          stdlib-roots
          (string.copy (& consumer.module-fallback))
          consumer.module-fallback-id)]
      (match program
        [(Program decls-box)
          (match (compiler-load-decls-module-id-with-fallback
            (string.copy (& consumer.path))
            decls-box
            module-fallback.module
            module-fallback.module-id)
            [(Ok _ module-name-id)
              (not
                (sym_i64_env.sym-i64-contains-id
                  (& consumer.seen)
                  module-name-id))]
            [(Err _) false])]))
    false))

;; A copy of a parsed program. Declaration spans are keyed by the storage of
;; their list, so the copy aliases the original's.
(define (compiler-load-parsed-program-copy [program : (& ast.AstProgram)]) : ast.AstProgram
  (let
    [copy : ast.AstProgram (ast.clone-ast-program program)]
    (match program
      [(Program decls-box)
        (match (& copy)
          [(Program copy-box)
            (parser.compiler-parse-decl-origin-register-list-aliases!
              copy-box
              0
              decls-box)])])
    copy))

;; Records a program parsed for `key`, `claimed` when its parser keeps its
;; declarations.
(define (compiler-load-session-state-parsed-program-record!
  [state : (& CompilerLoadSessionState)]
  [key : CompilerLoadProgramCacheKey]
  [pools : ast.AstNodePoolContext]
  [program : (& ast.AstProgram)]
  [claimed : bool]) : unit
  (let
    [table : CompilerLoadParsedPrograms
      (owned_view.compiler-owned-element-view state.parsed-programs 0)]
    [index : i64 table.len]
    ;; Slot storage outlives every load, so it grows in the session's owner
    ;; arena and is reused by the next load.
    (in-arena
      (unsafe
        (arena.from-raw-handle state.owner-arena))
      (when
        (>= index (array-length table.slots))
        (let
          [capacity : i64
            (if (< index 64)
              64
              (* index 2))]
          [slots : (__tl_dyn-array CompilerLoadParsedProgramSlot)
            (__tl_make-array CompilerLoadParsedProgramSlot capacity)]
          [flags : (__tl_dyn-array bool) (__tl_make-array bool capacity)]
          (for [old (iterator.range 0 index)]
            (set!
              (array-ref slots old)
              (owned_view.compiler-owned-element-view table.slots old))
            (set! (array-ref flags old) (array-ref table.claimed old)))
          (set! table.slots slots)
          (set! table.claimed flags)))
      (load_i64_i64_map.insert-ref! (&mut table.by-path) key.path-id index))
    (set!
      (array-ref table.slots index)
      (CompilerLoadParsedProgram
        key
        (ast.ast-node-pool-context-base-arena pools)
        (ast.ast-node-pool-context-expr-len pools)
        (compiler-load-parsed-program-copy program)))
    (set! (array-ref table.claimed index) claimed)
    (set! table.len (+ index 1))
    (owned_view.compiler-owned-cell-set! state.parsed-programs 0 table)))

;; A shared parse runs in three steps, so no borrow of the session state spans
;; the parse, which may reach it: look up the program this load parsed for
;; the source, parse on a miss, and record what was parsed. A reader always
;; reuses a recorded program; a frame that keeps declarations reuses it only
;; while no other has claimed them, and parses its own copy otherwise.
(define (compiler-load-session-state-parsed-program-lookup
  [state : (& CompilerLoadSessionState)]
  [serve : bool]
  [key : (& key CompilerLoadProgramCacheKey)]
  [pools : ast.AstNodePoolContext]
  [consumer : (& CompilerLoadParsedProgramConsumer)]
  [stdlib-roots : (& svec.Vec)]) : CompilerLoadParsedProgramUse
  (let
    [index : i64
      (if serve
        (compiler-load-session-state-parsed-program-index state key pools)
        -1)]
    [table : CompilerLoadParsedPrograms
      (owned_view.compiler-owned-element-view state.parsed-programs 0)]
    (when
      (>= index 0)
      (match (& (array-ref table.slots index))
        [(CompilerLoadParsedProgram _ _ _ program)
          (let
            [keeps : bool
              (compiler-load-parsed-program-keeps-decls?
                consumer
                program
                stdlib-roots)]
            (unless
              (and keeps (array-ref table.claimed index))
              (when keeps (set! (array-ref table.claimed index) true))
              (return
                (CompilerLoadParsedProgramReuse
                  (compiler-load-parsed-program-copy program)))))]
        [(CompilerLoadParsedProgramEmpty) unit]))
    (CompilerLoadParsedProgramParse)))

;; Records a successful parse of a source this load has not recorded yet.
(define (compiler-load-session-state-parsed-program-note!
  [state : (& CompilerLoadSessionState)]
  [serve : bool]
  [key : CompilerLoadProgramCacheKey]
  [pools : ast.AstNodePoolContext]
  [parsed : (& parser.ResultAstProgramDiagnostic)]
  [consumer : (& CompilerLoadParsedProgramConsumer)]
  [stdlib-roots : (& svec.Vec)]) : unit
  (match parsed
    [(Ok program)
      (when
        (and
          serve
          (<
            (compiler-load-session-state-parsed-program-index
              state
              (& key)
              pools)
            0))
        (compiler-load-session-state-parsed-program-record!
          state
          key
          pools
          program
          (compiler-load-parsed-program-keeps-decls?
            consumer
            program
            stdlib-roots)))]
    [(Err _) unit]))

;; A shared parse into `pools`, through the session program cache when
;; `cache-current`. Failures are left to the caller to recover.
(define (compiler-load-session-state-parse-shared
  [state : (& CompilerLoadSessionState)]
  [serve : bool]
  [cache-current : bool]
  [kind : CompilerLoadProgramSourceKind]
  [path : (& str)]
  [path-id : i64]
  [source : (& str)]
  [cfgs : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [consumer : (& CompilerLoadParsedProgramConsumer)]
  [stdlib-roots : (& svec.Vec)]) : parser.ResultAstProgramDiagnostic
  (let
    [embedded : bool
      (match (& kind)
        [(CompilerLoadProgramEmbedded) true]
        [(CompilerLoadProgramFile) false])]
    [key : CompilerLoadProgramCacheKey
      (CompilerLoadProgramCacheKey kind path-id cfgs)]
    (match (compiler-load-session-state-parsed-program-lookup
      state
      serve
      (& key)
      pools
      consumer
      stdlib-roots)
      [(CompilerLoadParsedProgramReuse program)
        (parser.ResultAstProgramDiagnostic.Ok program)]
      [(CompilerLoadParsedProgramParse)
        (let
          [parsed : parser.ResultAstProgramDiagnostic
            (cond
              [(and embedded cache-current)
                (compiler-load-parse-embedded-source-diagnostic-session-id-with-pools
                  state
                  (string.copy path)
                  path-id
                  source
                  cfgs
                  pools)]
              [embedded
                (compiler-load-parse-source-diagnostic-escaping-with-pools
                  (string.copy path)
                  source
                  cfgs
                  pools)]
              [cache-current
                (compiler-load-parse-file-diagnostic-session-id-with-pools
                  state
                  (string.copy path)
                  path-id
                  stdlib-roots
                  cfgs
                  pools)]
              [else
                (compiler-load-parse-file-diagnostic-detached-with-pools
                  state
                  (string.copy path)
                  cfgs
                  pools)])]
          (compiler-load-session-state-parsed-program-note!
            state
            serve
            key
            pools
            (& parsed)
            consumer
            stdlib-roots)
          parsed)])))

(define (compiler-load-session-state-program-admission-fill!
  [state : (& state CompilerLoadSessionState)]
  [index : i64]) : unit
  (unless
    (>= index compiler-load-program-cache-capacity)
    (owned_view.compiler-owned-cell-set!
      state.program-admission
      index
      (CompilerLoadProgramAdmissionEmpty))
    (compiler-load-session-state-program-admission-fill! state (+ index 1))))

(define (compiler-load-session-state-program-admission-clear!
  [state : (&mut state CompilerLoadSessionState)]) : unit
  (compiler-load-session-state-program-admission-fill! state 0)
  (set! (array-ref state.program-admission-ready 0) true))

(define (compiler-load-session-state-program-admission-ensure!
  [state : (&mut state CompilerLoadSessionState)]) : unit
  (if (array-ref state.program-admission-ready 0)
    unit
    (compiler-load-session-state-program-admission-clear! state)))

(define (compiler-load-session-state-program-admission-contains-from?
  [state : (& CompilerLoadSessionState)]
  [key : (& key CompilerLoadProgramCacheKey)]) : bool
  (for [index (iterator.range 0 compiler-load-program-cache-capacity)]
    (match (array-ref state.program-admission index)
      [(CompilerLoadProgramAdmissionEmpty) (break)]
      [(CompilerLoadProgramAdmissionFull slot-key)
        (when
          (compiler-load-program-cache-key-equal? (& slot-key) key)
          (return true))]))
  false)

(define (compiler-load-session-state-program-admission-contains?
  [state : (& CompilerLoadSessionState)]
  [key : (& key CompilerLoadProgramCacheKey)]) : bool
  (compiler-load-session-state-program-admission-ensure!
    (&mut (compiler-load-session-state-shared-view state)))
  (compiler-load-session-state-program-admission-contains-from? state key))

(define (compiler-load-program-admission-contains?
  [key : CompilerLoadProgramCacheKey]) : bool
  (compiler-load-session-state-program-admission-contains?
    (& compiler-load-active-session-state)
    key))

(define (compiler-load-session-state-program-admission-record-at
  [state : (&mut state CompilerLoadSessionState)]
  [key : CompilerLoadProgramCacheKey]) : bool
  (for [index (iterator.range 0 compiler-load-program-cache-capacity)]
    (match (array-ref state.program-admission index)
      [(CompilerLoadProgramAdmissionEmpty)
        (set!
          (array-ref state.program-admission index)
          (CompilerLoadProgramAdmissionFull key))
        (return true)]
      [(CompilerLoadProgramAdmissionFull slot-key)
        (when
          (compiler-load-program-cache-key-equal? (& slot-key) (& key))
          (return true))]))
  false)

(define (compiler-load-session-state-program-admission-record
  [state : (&mut state CompilerLoadSessionState)]
  [key : CompilerLoadProgramCacheKey]) : bool
  (compiler-load-session-state-program-admission-ensure! state)
  (compiler-load-session-state-program-admission-record-at state key))

(define (compiler-load-session-state-program-admission-record-persistent
  [state : (& CompilerLoadSessionState)]
  [key : CompilerLoadProgramCacheKey]) : bool
  (if (compiler-load-session-state-program-admission-contains? state key)
    true
    (let
      [persistent-key : CompilerLoadProgramCacheKey
        (in-arena
          (unsafe
            (arena.from-raw-handle ast.node-pool-base-arena))
          (compiler-load-program-cache-key-copy key))]
      (compiler-load-session-state-program-admission-record
        (&mut (compiler-load-session-state-shared-view state))
        persistent-key))))

(define (compiler-load-program-admission-record-persistent
  [key : CompilerLoadProgramCacheKey]) : bool
  (compiler-load-session-state-program-admission-record-persistent
    (& compiler-load-active-session-state)
    key))

;; Refresh the session's intern floor when the bound table grew past it. A
;; session wired to an intern state reads that state's own cells, so floor
;; bookkeeping for a non-installed state never consults whichever table is
;; globally active; when the wired state is the installed one the live
;; compatibility count is authoritative for it, matching the legacy path
;; exactly. Legacy (unwired) sessions keep the compatibility-global path.
(define (compiler-load-session-state-intern-floor-refresh!
  [state : CompilerLoadSessionState]
  [old-intern-floor : i64]) : unit
  (if (array-ref state.intern-state-ready 0)
    (let
      [interns : (&mut state ci.InternCompatState)
        (&mut (array-ref state.intern-state 0))]
      [new-intern-floor : i64
        (if (=
          (ci.intern-active-table-id)
          (ci.intern-compat-state-table-id interns))
          (ci.intern-pool-len)
          (ci.intern-compat-state-pool-len interns))]
      (when
        (> new-intern-floor old-intern-floor)
        (ci.intern-compat-state-persistent-arena-floor-refresh! interns)
        (set! (array-ref state.intern-floor 0) new-intern-floor)))
    (let
      [new-intern-floor : i64 (ci.intern-pool-len)]
      (when
        (> new-intern-floor old-intern-floor)
        (ci.intern-persistent-arena-floor-refresh!)
        (set! (array-ref state.intern-floor 0) new-intern-floor)))))

(defstruct CompilerLoadReaderFloor
  (publication i64)
  (reader-generation i64)
  (rows i64)
  (origin-generation i64)
  (origins parser.CompilerParseOriginCheckpoint))

;; The spanned reader pool is shared even by nested load sessions. A cold
;; import or prelude published in any such session can retain the intervening
;; rows. Only a terminal caller with an unchanged publication may rewind.
(define compiler-load-reader-publication : i64
  0)

(define (compiler-load-reader-floor-at [storage : i64]) : CompilerLoadReaderFloor
  (CompilerLoadReaderFloor
    compiler-load-reader-publication
    (reader.sp-node-pool-reset-generation-value)
    (reader.sp-node-pool-len)
    (parser.compiler-parse-origin-word storage 1)
    (parser.compiler-parse-origin-checkpoint storage)))

(define (compiler-load-session-reader-floor) : CompilerLoadReaderFloor
  (compiler-load-reader-floor-at
    (parser.compiler-parse-origin-storage
      (parser.compiler-parse-control-from-cfg (sym_i64_env.sym-i64-empty)))))

;; A serial edit appends to the same pool as its cold imports. The durable
;; prefix includes everything allocated before the last admission, since its
;; pooled rows may reference those addresses. The suffix belongs to the edit.
(define compiler-load-edit-owner : i64
  0)
(define compiler-load-edit-mark : i64
  0)
(define compiler-load-edit-can-rewind : bool
  false)
(define compiler-load-edit-reader-floor : CompilerLoadReaderFloor
  (CompilerLoadReaderFloor 0 0 0 0 (parser.CompilerParseOriginCheckpoint 0 0 0)))
(define compiler-load-edit-expansion-floor : ci.InternExpansionCheckpoint
  (ci.intern-expansion-checkpoint))

(define (compiler-load-edit-storage-checkpoint! [owner : i64]) : unit
  ;; A nested import can publish while its caller is using scratch. Capture
  ;; the expansion descriptors and edit mark at the serial edit boundary.
  (in-arena
    (unsafe
      (arena.from-raw-handle owner))
    (set! compiler-load-edit-expansion-floor (ci.intern-expansion-checkpoint))
    (set! compiler-load-edit-mark (arena.tl_region_mark))))

(define (compiler-load-edit-checkpoint!) : unit
  (when
    (> compiler-load-edit-owner 0)
    ;; A nested parser may have installed a different interner. Observe the
    ;; standalone sidecar without synchronizing it to that temporary table.
    (set!
      compiler-load-edit-reader-floor
      (compiler-load-reader-floor-at
        (parser.compiler-parse-standalone-origin-storage)))
    (compiler-load-edit-storage-checkpoint! compiler-load-edit-owner)))

(define (compiler-load-edit-begin! [owner : i64]) : unit
  (ast.ast-node-pool-edit-owner-set! owner)
  (parser.compiler-parse-edit-owner-set! owner)
  (set! compiler-load-edit-owner owner)
  (set! compiler-load-edit-can-rewind true)
  (compiler-load-edit-storage-checkpoint! owner))

(define (compiler-load-edit-end!) : unit
  (ast.ast-node-pool-edit-owner-set! 0)
  (parser.compiler-parse-edit-owner-set! 0)
  (when
    compiler-load-edit-can-rewind
    (ci.intern-expansion-rollback!
      (unsafe
        (ptr-read (ptr-addr-of compiler-load-edit-expansion-floor))))
    (in-arena
      (unsafe
        (arena.from-raw-handle compiler-load-edit-owner))
      (unsafe
        (arena.tl_region_reset compiler-load-edit-mark))))
  (set! compiler-load-edit-owner 0))

(define (compiler-load-session-state-note-persistent!
  [state : (& CompilerLoadSessionState)]) : unit
  (+= compiler-load-reader-publication 1)
  (compiler-load-edit-checkpoint!)
  (if (>
    (ast.ast-node-pool-len)
    (compiler-load-session-state-ast-floor-value state))
    (begin
      (owned_view.compiler-owned-cell-set!
        state.ast-floor
        0
        (ast.ast-node-pool-len))
      (ast.ast-node-protected-floor-set! (ast.ast-node-pool-len)))
    unit)
  (if (>
    (ast.ty-node-pool-len)
    (compiler-load-session-state-ty-floor-value state))
    (owned_view.compiler-owned-cell-set!
      state.ty-floor
      0
      (ast.ty-node-pool-len))
    unit)
  (compiler-load-session-state-intern-floor-refresh!
    (owned_view.compiler-owned-reference-shared-view state)
    (compiler-load-session-state-intern-floor-value state)))

(define (compiler-load-session-note-persistent!) : unit
  (compiler-load-session-state-note-persistent!
    (& compiler-load-active-session-state)))

(define (compiler-load-session-state-note-persistent-interns!
  [state : CompilerLoadSessionState]) : unit
  (compiler-load-session-state-intern-floor-refresh!
    (owned_view.compiler-owned-shared-view state)
    (compiler-load-session-state-intern-floor-value state)))

(define (compiler-load-session-state-note-persistent-with-pools!
  [state : (& CompilerLoadSessionState)]
  [pools : ast.AstNodePoolContext]) : unit
  (+= compiler-load-reader-publication 1)
  (compiler-load-edit-checkpoint!)
  (if (>
    (ast.ast-node-pool-context-expr-len pools)
    (compiler-load-session-state-ast-floor-value state))
    (begin
      (owned_view.compiler-owned-cell-set!
        state.ast-floor
        0
        (ast.ast-node-pool-context-expr-len pools))
      (ast.ast-node-protected-floor-set!
        (ast.ast-node-pool-context-expr-len pools)))
    unit)
  (if (>
    (ast.ast-node-pool-context-type-len pools)
    (compiler-load-session-state-ty-floor-value state))
    (owned_view.compiler-owned-cell-set!
      state.ty-floor
      0
      (ast.ast-node-pool-context-type-len pools))
    unit)
  (compiler-load-session-state-intern-floor-refresh!
    (owned_view.compiler-owned-reference-shared-view state)
    (compiler-load-session-state-intern-floor-value state)))

(define (compiler-load-session-state-ast-floor-value
  [state : (& state CompilerLoadSessionState)]) : i64
  (array-ref state.ast-floor 0))

(define (compiler-load-session-ast-floor-value) : i64
  (compiler-load-session-state-ast-floor-value
    (& compiler-load-active-session-state)))

(define (compiler-load-session-state-ty-floor-value
  [state : (& state CompilerLoadSessionState)]) : i64
  (array-ref state.ty-floor 0))

(define (compiler-load-session-ty-floor-value) : i64
  (compiler-load-session-state-ty-floor-value
    (& compiler-load-active-session-state)))

(define (compiler-load-session-state-intern-floor-value
  [state : (& state CompilerLoadSessionState)]) : i64
  (array-ref state.intern-floor 0))

(define (compiler-load-session-intern-floor-value) : i64
  (compiler-load-session-state-intern-floor-value
    (& compiler-load-active-session-state)))

(define (compiler-load-session-state-floors-set!
  [state : (& CompilerLoadSessionState)]
  [ast-floor : i64]
  [ty-floor : i64]
  [intern-floor : i64]) : unit
  (owned_view.compiler-owned-cell-set! state.ast-floor 0 ast-floor)
  (ast.ast-node-protected-floor-set! ast-floor)
  (owned_view.compiler-owned-cell-set! state.ty-floor 0 ty-floor)
  (owned_view.compiler-owned-cell-set! state.intern-floor 0 intern-floor))

(define (compiler-load-session-floors-set!
  [ast-floor : i64]
  [ty-floor : i64]
  [intern-floor : i64]) : unit
  (compiler-load-session-state-floors-set!
    (& compiler-load-active-session-state)
    ast-floor
    ty-floor
    intern-floor))

(define (compiler-load-session-state-use!
  [state : (& state CompilerLoadSessionState)]) : unit
  (let
    [state : CompilerLoadSessionState
      (owned_view.compiler-owned-reference-shared-view state)]
    (set! (array-ref state.intern-state-ready 0) false)
    (set! compiler-load-active-session-state state)))

;; Reinstall a displaced session exactly as it was saved, without touching its
;; intern-state flags. Only this module may write the active-session global.
(define (compiler-load-session-state-restore!
  [state : CompilerLoadSessionState]) : unit
  (set! compiler-load-active-session-state state))

(define (compiler-load-session-state-use-with-intern-state!
  [state : (& state CompilerLoadSessionState)]
  [intern-state : ci.InternCompatState]) : unit
  (let
    [state : CompilerLoadSessionState
      (owned_view.compiler-owned-reference-shared-view state)]
    (set! (array-ref state.intern-state 0) intern-state)
    (set! (array-ref state.intern-state-ready 0) true)
    (set! compiler-load-active-session-state state)))

;; Read the interner that defines this session's id domain. Production driver
;; sessions bind an explicit owner before load starts; the active-table capture
;; is retained only for standalone/test sessions created through the legacy
;; `compiler-load-session-state-use!` adapter.
(define (compiler-load-session-state-interns
  [state : (& state CompilerLoadSessionState)]) : ci.InternCompatState
  (if (array-ref state.intern-state-ready 0)
    (owned_view.compiler-owned-array-element-shared-view state.intern-state 0)
    (ci.intern-compat-state-capture-active)))

;; Intern into the table that gives this load session's id-keyed caches their
;; meaning. Explicit driver sessions never intern through a compatibility
;; table another job installed; standalone adapters retain the historical
;; active-table fallback until they bind an owner.
(define (compiler-load-session-state-intern
  [state : CompilerLoadSessionState]
  [name : String]) : i64
  (if (array-ref state.intern-state-ready 0)
    (let
      [interns : (&mut state ci.InternCompatState)
        (&mut (array-ref state.intern-state 0))]
      ;; The compatibility bridge keeps its active scalar cursor outside the
      ;; state record. While this session owns the installed table, that live
      ;; cursor is authoritative; recapture it after the insertion. A session
      ;; whose owner is not installed stays entirely explicit and cannot touch
      ;; an unrelated job's table.
      (if (=
        (ci.intern-active-table-id)
        (ci.intern-compat-state-table-id interns))
        (let
          [id : i64 (ci.intern name)]
          (ci.intern-compat-state-capture-from-globals! interns)
          id)
        (ci.intern-compat-state-intern interns (& name))))
    (ci.intern name)))

(define (compiler-load-session-cache-enable!) : unit
  (set!
    (array-ref
      (__tl-project-field compiler-load-active-session-state cache-enabled)
      0)
    true))

(define (compiler-load-session-state-program-cache-disable!
  [state : CompilerLoadSessionState]) : unit
  (compiler-load-session-state-program-cache-set-enabled-cell!
    (owned_view.compiler-owned-shared-view state)
    false)
  (set! (array-ref state.program-cache-ready 0) false)
  (set! (array-ref state.program-admission-ready 0) false)
  (set! (array-ref state.program-cache-hit-count 0) 0)
  (set! (array-ref state.program-cache-miss-count 0) 0)
  (set! (array-ref state.program-cache-store-count 0) 0))

(define (compiler-load-session-program-cache-disable!) : unit
  (set!
    (array-ref
      (__tl-project-field
        compiler-load-active-session-state
        program-cache-enabled)
      0)
    false)
  (compiler-load-program-cache-clear!))

(define (compiler-load-session-state-program-cache-enabled?
  [state : (& state CompilerLoadSessionState)]) : bool
  (array-ref state.program-cache-enabled 0))

(define (compiler-load-session-program-cache-enabled?) : bool
  (compiler-load-session-state-program-cache-enabled?
    (& compiler-load-active-session-state)))

(define (compiler-load-session-program-cache-enable!) : unit
  (set!
    (array-ref
      (__tl-project-field
        compiler-load-active-session-state
        program-cache-enabled)
      0)
    true))

(define (compiler-load-session-cache-disable-for-test!) : unit
  (set!
    compiler-load-active-session-state
    (compiler-load-session-state-new-for-invocation
      (& compiler-load-active-session-state)))
  (set!
    (array-ref
      (__tl-project-field compiler-load-active-session-state cache-enabled)
      0)
    false)
  (set!
    (array-ref
      (__tl-project-field
        compiler-load-active-session-state
        program-cache-enabled)
      0)
    true)
  (compiler-load-session-floors-set! 0 0 0)
  (compiler-load-program-cache-clear!)
  (compiler-load-runtime-prelude-cache-clear!))

;; Retire every cache and floor owned by the active serial compiler session.
;; The replacement state is installed before the global pool/intern reset so
;; those resets cannot preserve the old session's floors. Callers must invoke
;; this while allocating in the arena that will outlive the retired session.
(define (compiler-load-session-fresh-reset!) : unit
  (set!
    compiler-load-active-session-state
    (compiler-load-session-state-new-for-invocation
      (& compiler-load-active-session-state)))
  (compiler-load-session-reset-pools!)
  ;; Fresh sessions retire every cached AST owner, so no declaration-origin
  ;; sidecar keyed by a retired storage address may survive into the next run.
  (reader.sp-node-pool-reset!)
  (compiler-load-session-reset-interns!)
  (ci.intern-persistent-arena-reset!)
  (compiler-load-session-floors-set! 0 0 0)
  (compiler-load-program-cache-clear!)
  (compiler-load-runtime-prelude-cache-clear!))

(define (compiler-load-session-cache-enabled?) : bool
  (array-ref
    (__tl-project-field compiler-load-active-session-state cache-enabled)
    0))

(define (compiler-load-session-state-embedded-stdlib-source-used?
  [state : (& CompilerLoadSessionState)]) : bool
  (array-ref state.cache-enabled 1))

(define (compiler-load-session-state-note-embedded-stdlib-source!
  [state : (& CompilerLoadSessionState)]) : unit
  (owned_view.compiler-owned-cell-set! state.cache-enabled 1 true))

;; Canonical ids of modules whose source matches the embedded stdlib payload.
;; The owning session's intern table gives these ids meaning: embedded source
;; and disk source byte-identical to it once prepared as the payload prepares
;; it (inline tests blanked, #8713; prose comments cut, #8659) may use the
;; catalog, while modified or otherwise untrusted roots must expand from their
;; own source.
(define (compiler-load-session-state-provenance-arena-value
  [state : CompilerLoadSessionState]) : i64
  (if (array-ref state.intern-state-ready 0)
    (ci.intern-compat-state-persistent-arena-current-head
      (array-ref state.intern-state 0))
    (array-ref state.embedded-provenance-owner-arena 0)))

(cfg
  test
  (define compiler-load-test-live-cache-owners : i64
    0))

;; These cache owners belong to one load session, including short-lived
;; package command sessions created by the editor.
(define (compiler-load-cache-arena-make) : i64
  (cfg test (+= compiler-load-test-live-cache-owners 1) unit)
  (arena.tl_arena_make_small))

(define (compiler-load-cache-arena-destroy! [owner : i64]) : unit
  (cfg test (-= compiler-load-test-live-cache-owners 1) unit)
  (unsafe
    (arena.tl_arena_destroy owner)))

(define (compiler-load-session-state-embedded-provenance-arena
  [state : (& state CompilerLoadSessionState)]) : i64
  (if (array-ref state.intern-state-ready 0)
    (ci.intern-compat-state-persistent-arena-current-head
      (array-ref state.intern-state 0))
    (begin
      (if (= (array-ref state.embedded-provenance-owner-arena 0) 0)
        (owned_view.compiler-owned-cell-set!
          state.embedded-provenance-owner-arena
          0
          (compiler-load-cache-arena-make))
        unit)
      (array-ref state.embedded-provenance-owner-arena 0))))

(define (compiler-load-session-state-embedded-module-ids-shared-view
  [state : CompilerLoadSessionState]) : sym_i64_env.SymI64Env
  (array-ref state.embedded-stdlib-provenance.module-ids 0))

(define (compiler-load-session-state-embedded-equivalence-cache-shared-view
  [state : (& CompilerLoadSessionState)]) : sym_i64_env.SymI64Env
  (array-ref state.embedded-stdlib-provenance.equivalence-cache 0))

(define (compiler-load-session-state-embedded-provenance-noted?
  [state : (& CompilerLoadSessionState)]) : bool
  (array-ref state.embedded-stdlib-provenance.noted 0))

;; End the current load's stdlib resolution on STATE. The resolver keeps a
;; load's local tree and settled sources on the session active as it resolves,
;; and one load can span STATE, the active session and the default one serial
;; helpers fall back to (a driver loads its prelude on the default session,
;; then its entry on its own), so they end on each and the next in-process
;; load starts clean.
(define (compiler-load-session-state-load-resolution-end!
  [state : (& state CompilerLoadSessionState)]) : unit
  (compiler-load-session-state-load-resolution-reset! state)
  (compiler-load-session-state-load-resolution-reset!
    (& compiler-load-active-session-state))
  (compiler-load-session-state-load-resolution-reset!
    (&
      (compiler-load-global-array-element-shared-view
        compiler-load-default-session-state
        0))))

;; Drop the local stdlib tree, the sources settled for the current load and
;; the programs it parsed.
(define (compiler-load-session-state-load-resolution-reset!
  [state : (& state CompilerLoadSessionState)]) : unit
  (compiler-load-session-state-parsed-programs-clear! state)
  (owned_view.compiler-owned-cell-set!
    state.embedded-stdlib-provenance.resolved-embedded
    0
    (compiler-load-no-stdlib-roots))
  (owned_view.compiler-owned-cell-set!
    state.embedded-stdlib-provenance.resolved-disk
    0
    (compiler-load-no-stdlib-roots))
  (owned_view.compiler-owned-cell-set!
    state.embedded-stdlib-provenance.local-tree
    0
    (compiler-load-no-stdlib-roots)))

(define (compiler-load-session-state-embedded-provenance-reset!
  [state : (& state CompilerLoadSessionState)]) : unit
  (compiler-load-session-state-embedded-provenance-clear! state)
  (compiler-load-session-state-load-resolution-end! state))

;; Reset STATE's embedded provenance and destroy its owner arena, touching no
;; other session.
(define (compiler-load-session-state-embedded-provenance-clear!
  [state : (& state CompilerLoadSessionState)]) : unit
  (owned_view.compiler-owned-cell-set!
    state.embedded-stdlib-provenance.module-ids
    0
    (sym_i64_env.sym-i64-empty))
  (owned_view.compiler-owned-cell-set!
    state.embedded-stdlib-provenance.embedded-source-paths
    0
    (sym_i64_env.sym-i64-empty))
  (owned_view.compiler-owned-cell-set!
    state.embedded-stdlib-provenance.equivalence-cache
    0
    (sym_i64_env.sym-i64-empty))
  (owned_view.compiler-owned-cell-set!
    state.embedded-stdlib-provenance.canonical-paths
    0
    (sym_i64_env.sym-i64-empty))
  (owned_view.compiler-owned-cell-set!
    state.embedded-stdlib-provenance.suffix-claims
    0
    (sym_i64_env.sym-i64-empty))
  (owned_view.compiler-owned-cell-set!
    state.embedded-stdlib-provenance.roots
    0
    (compiler-load-no-stdlib-roots))
  (compiler-load-session-state-load-resolution-reset! state)
  (owned_view.compiler-owned-cell-set!
    state.embedded-stdlib-provenance.tli-stdlib-provenance-ids
    0
    (sym_i64_env.sym-i64-empty))
  (owned_view.compiler-owned-cell-set!
    state.embedded-stdlib-provenance.noted
    0
    false)
  (owned_view.compiler-owned-cell-set!
    state.embedded-stdlib-provenance.prelude-failure
    0
    (CompilerLoadPreludeFailure -1 false))
  (let
    [owner : i64 (array-ref state.embedded-provenance-owner-arena 0)]
    (owned_view.compiler-owned-cell-set!
      state.embedded-provenance-owner-arena
      0
      0)
    (if (> owner 0)
      (compiler-load-cache-arena-destroy! owner)
      unit)))

;; Retire the cache owners a package child session creates lazily, its
;; dotted-path cache and embedded provenance owners, with the session; nothing
;; else releases them once the child is dropped (#8529). Only the child's own
;; state changes: its parent may still be in a load.
(define (compiler-load-session-state-retire-child-cache-owners!
  [state : CompilerLoadSessionState]) : unit
  (compiler-load-session-state-embedded-provenance-clear! (& state))
  (compiler-load-session-state-dotted-path-cache-reset! state))

(define compiler-load-stdlib-origin-trusted : i64
  1)
(define compiler-load-stdlib-origin-embedded : i64
  2)

(define (compiler-load-session-state-note-stdlib-origin!
  [state : (& state CompilerLoadSessionState)]
  [path : (& str)]
  [embedded? : bool]) : unit
  (let
    [state : CompilerLoadSessionState
      (owned_view.compiler-owned-reference-shared-view state)]
    [source-path : String (string.copy path)]
    [id : i64
      (compiler-load-session-state-intern
        (owned_view.compiler-owned-shared-view state)
        (compiler-load-canonical-module-id-from-path path))]
    (when
      embedded?
      (compiler-load-session-state-note-embedded-path!
        (& state)
        (& source-path)))
    ;; The map head belongs to this session. Its nodes outlive load-scoped
    ;; scratch arenas and remain valid until the next session intern reset.
    (in-arena
      (unsafe
        (arena.from-raw-handle
          (compiler-load-session-state-embedded-provenance-arena state)))
      (when
        embedded?
        (let
          [paths : sym_i64_env.SymI64Env
            (array-ref state.embedded-stdlib-provenance.embedded-source-paths 0)]
          [path-id : i64
            (compiler-load-session-state-intern
              (owned_view.compiler-owned-shared-view state)
              (compiler-load-normalize-path path))]
          (unless
            (sym_i64_env.sym-i64-contains-id (& paths) path-id)
            (set!
              (array-ref
                state.embedded-stdlib-provenance.embedded-source-paths
                0)
              (sym_i64_env.sym-i64-bind-id paths path-id 1)))))
      (set!
        (array-ref state.embedded-stdlib-provenance.module-ids 0)
        (sym_i64_env.sym-i64-bind-id
          (array-ref state.embedded-stdlib-provenance.module-ids 0)
          id
          (if embedded?
            compiler-load-stdlib-origin-embedded
            (sym_i64_env.sym-i64-lookup-id-or
              (& (array-ref state.embedded-stdlib-provenance.module-ids 0))
              id
              compiler-load-stdlib-origin-trusted)))))))

;; Hydrated and source-equivalent modules are trusted for macro routing,
;; but hydration did not read the canonical text of their declarations.
(define (compiler-load-session-state-note-embedded-module!
  [state : (& state CompilerLoadSessionState)]
  [path : (& str)]) : unit
  (compiler-load-session-state-note-stdlib-origin! state path false))

(define (compiler-load-note-embedded-module! [path : (& str)]) : unit
  (let
    [state (compiler-load-active-session-state-shared-view)]
    (compiler-load-session-state-note-stdlib-origin! state path true)))

;: A stdlib module resolved from a root (or the working directory) whose
;: source, prepared as the payload prepares it (inline tests blanked, #8713;
;: prose comments cut, #8659), is byte-identical to the embedded payload's
;: copy carries embedded provenance for the macro route: the source-bound
;: catalog is exact for it by construction, since inline tests define nothing
;: outside `--cfg test` and comments define nothing, and any other user
;: modification breaks the equality and keeps that module on source
;: interpretation. Cached per suffix; the compare runs
;: once per module per session, and in a batch that retains proofs, once per
;: module per process while its disk text is unchanged (#8765). Every call
;: also notes the module's canonical name identity, whether or not the source
;: matches.
(define (compiler-load-session-state-note-embedded-equivalent-if-matching!
  [state : (& CompilerLoadSessionState)]
  [suffix : String]
  [disk-path : (& str)]) : unit
  (let
    [key : i64
      (compiler-load-session-state-intern
        (owned_view.compiler-owned-reference-shared-view state)
        (string.copy suffix))]
    [_canonical : unit
      (compiler-load-session-state-note-stdlib-path!
        state
        key
        (string.copy suffix)
        (& (string.copy disk-path)))]
    [cache : sym_i64_env.SymI64Env
      (compiler-load-session-state-embedded-equivalence-cache-shared-view state)]
    (if (sym_i64_env.sym-i64-contains-id cache key)
      unit
      (let
        [outcome : i64
          (compiler-load-session-state-stdlib-equivalence-outcome
            state
            (& (string.copy suffix))
            (& (string.copy disk-path)))]
        (in-arena
          (unsafe
            (arena.from-raw-handle
              (compiler-load-session-state-embedded-provenance-arena state)))
          (owned_view.compiler-owned-cell-set!
            state.embedded-stdlib-provenance.equivalence-cache
            0
            (sym_i64_env.sym-i64-bind-id
              (compiler-load-session-state-embedded-equivalence-cache-shared-view
                state)
              key
              outcome)))
        (when
          (= outcome 1)
          (compiler-load-session-state-note-stdlib-origin!
            state
            (& (str_cat.str-cat "stdlib/" suffix))
            false)
          (owned_view.compiler-owned-cell-set!
            state.embedded-stdlib-provenance.noted
            0
            true))))))

(define (compiler-load-session-state-stdlib-proofs
  [state : (& state CompilerLoadSessionState)]) : CompilerLoadStdlibProofs
  (owned_view.compiler-owned-array-element-shared-view
    state.embedded-stdlib-provenance.retained-proofs
    0))

;: Keep stdlib trusted-source proofs across this session's later batch entries.
(define (compiler-load-session-state-retain-stdlib-proofs!
  [state : (& state CompilerLoadSessionState)]) : unit
  (when
    (= (compiler-load-session-state-stdlib-proofs state).arena 0)
    (owned_view.compiler-owned-cell-set!
      state.embedded-stdlib-provenance.retained-proofs
      0
      (CompilerLoadStdlibProofs
        (__tl_make-array CompilerLoadStdlibProof 0)
        0
        (arena.tl_arena_make_small)))))

;: Drop the retained proofs and stop retaining.
(define (compiler-load-session-state-release-stdlib-proofs!
  [state : (& state CompilerLoadSessionState)]) : unit
  (let
    [owner : i64 (compiler-load-session-state-stdlib-proofs state).arena]
    (owned_view.compiler-owned-cell-set!
      state.embedded-stdlib-provenance.retained-proofs
      0
      (CompilerLoadStdlibProofs (__tl_make-array CompilerLoadStdlibProof 0) 0 0))
    (when
      (> owner 0)
      (unsafe
        (arena.tl_arena_destroy owner)))))

(define (compiler-load-stdlib-proof-index
  [proofs : (& proofs CompilerLoadStdlibProofs)]
  [suffix : (& suffix str)]) : i64
  (let
    [index : i64 0]
    [found : i64 -1]
    (while (and (< found 0) (< index proofs.len))
      (when
        (string.eq (& (array-ref proofs.slots index).suffix) suffix)
        (set! found index))
      (+= index 1))
    found))

;: Record SUFFIX's proof from DISK-TEXT, which matched its embedded copy, when
;: the session retains proofs. It replaces an older proof for the same suffix.
(define (compiler-load-session-state-retain-stdlib-proof!
  [state : (& state CompilerLoadSessionState)]
  [suffix : (& suffix str)]
  [disk-text : (& disk-text str)]) : unit
  (let
    [proofs : CompilerLoadStdlibProofs
      (compiler-load-session-state-stdlib-proofs state)]
    (when
      (> proofs.arena 0)
      (in-arena
        (unsafe
          (arena.from-raw-handle proofs.arena))
        (match (ces.compiler-embedded-stdlib-dropped-spans disk-text)
          [(NoDropped) unit]
          [(SomeDropped dropped)
            (let
              [proof : CompilerLoadStdlibProof
                (CompilerLoadStdlibProof (string.copy suffix) dropped)]
              [slot : i64 (compiler-load-stdlib-proof-index (& proofs) suffix)]
              (if (>= slot 0)
                (set! (array-ref proofs.slots slot) proof)
                (let
                  [capacity : i64 (array-length proofs.slots)]
                  [slots : (__tl_dyn-array CompilerLoadStdlibProof)
                    (if (< proofs.len capacity)
                      proofs.slots
                      (let
                        [grown : (__tl_dyn-array CompilerLoadStdlibProof)
                          (__tl_make-array
                            CompilerLoadStdlibProof
                            (if (< capacity 16)
                              16
                              (* capacity 2)))]
                        (for [index (iterator.range 0 proofs.len)]
                          (set!
                            (array-ref grown index)
                            (owned_view.compiler-owned-array-element-shared-view
                              proofs.slots
                              index)))
                        grown))]
                  (set! (array-ref slots proofs.len) proof)
                  (owned_view.compiler-owned-cell-set!
                    state.embedded-stdlib-provenance.retained-proofs
                    0
                    (CompilerLoadStdlibProofs
                      slots
                      (+ proofs.len 1)
                      proofs.arena)))))])))))

;: Whether DISK-TEXT is exactly the text of SUFFIX's retained proof, given the
;: embedded copy BLANKED.
(define (compiler-load-session-state-stdlib-proof-matches?
  [state : (& state CompilerLoadSessionState)]
  [suffix : (& suffix str)]
  [disk-text : (& disk-text str)]
  [blanked : (& blanked str)]) : bool
  (let
    [proofs : CompilerLoadStdlibProofs
      (compiler-load-session-state-stdlib-proofs state)]
    [slot : i64 (compiler-load-stdlib-proof-index (& proofs) suffix)]
    (and
      (>= slot 0)
      (ces.compiler-embedded-stdlib-source-matches-dropped?
        disk-text
        blanked
        (& (array-ref proofs.slots slot).dropped)))))

;: Whether SUFFIX's disk text at DISK-PATH matches its embedded copy: 1 when
;: the payload-prepared text equals the copy, -1 otherwise or with no copy. A
;: retained proof for the exact same text answers without scanning it.
(define (compiler-load-session-state-stdlib-equivalence-outcome
  [state : (& state CompilerLoadSessionState)]
  [suffix : (& str)]
  [disk-path : (& str)]) : i64
  (match (compiler-load-embedded-stdlib-source (string.copy suffix))
    [(CompilerEmbeddedStdlibSomeSource embedded-text)
      (let
        [disk-text : String
          (match (compiler-load-session-state-peek-source-text state disk-path)
            [(OkIoString text) text]
            [(ErrIoString _) (return -1)])]
        (cond
          [(compiler-load-session-state-stdlib-proof-matches?
              state
              suffix
              (& disk-text)
              (& embedded-text))
            1]
          [(ces.compiler-embedded-stdlib-source-matches-blanked?
            (& disk-text)
            (& embedded-text))
            (compiler-load-session-state-retain-stdlib-proof!
              state
              suffix
              (& disk-text))
            1]
          [else -1]))]
    [(CompilerEmbeddedStdlibNoSource) -1]))

(define (compiler-load-session-state-under-stdlib-root?
  [state : (& CompilerLoadSessionState)]
  [source : (& str)]) : bool
  (let
    [count : i64
      (array-length (& (array-ref state.embedded-stdlib-provenance.roots 0)))]
    (any? [index (iterator.range 0 count)]
      (source_overlay.compiler-source-path-under?
        (&
          (array-ref (array-ref state.embedded-stdlib-provenance.roots 0) index))
        source))))

(define (compiler-load-session-state-settled-stdlib-suffix
  [state : (& CompilerLoadSessionState)]
  [normalized : (& str)]
  [path-id : i64]) : String
  (let
    [paths : sym_i64_env.SymI64Env
      (array-ref state.embedded-stdlib-provenance.canonical-paths 0)]
    [suffix-id : i64 (sym_i64_env.sym-i64-lookup-id-or (& paths) path-id -1)]
    (if (>= suffix-id 0)
      (ci.intern-str suffix-id)
      (if (compiler-load-stdlib-import? normalized)
        (let
          [candidate : String (compiler-load-stdlib-suffix normalized)]
          [claims : sym_i64_env.SymI64Env
            (array-ref state.embedded-stdlib-provenance.suffix-claims 0)]
          (match (ci.intern-lookup (string.copy (& candidate)))
            [(InternLookupFound cand-id)
              (if (=
                (sym_i64_env.sym-i64-lookup-id-or (& claims) cand-id -1)
                path-id)
                candidate
                "")]
            [(InternLookupMissing) ""]))
        ""))))

;; When disk PATH is not under a configured stdlib root, return the embedded
;; stdlib suffix it was settled for, so the loader can verify the exact parsed
;; bytes and stamp `<embedded-stdlib>:stdlib/<suffix>` provenance on those
;; declarations alone without trusting sibling files (#11186).
(define (compiler-load-unconfigured-stdlib-disk-suffix
  [load-state : (& CompilerLoadSessionState)]
  [path : (& str)]) : CompilerLoadMaybePath
  (let
    [active : CompilerLoadSessionState
      (compiler-load-serial-test-session-state)]
    [canonical : String
      (compiler-load-canonical-path-at (& load-state.invocation-paths.cwd) path)]
    [active-canonical : String
      (compiler-load-canonical-path-at (& active.invocation-paths.cwd) path)]
    (if (or
      (compiler-load-session-state-under-stdlib-root? load-state (& canonical))
      (compiler-load-session-state-under-stdlib-root?
        (& active)
        (& active-canonical)))
      (CompilerLoadNoPath)
      (let
        [normalized : String (compiler-load-normalize-path path)]
        [suffix : String
          (match (ci.intern-lookup (string.copy (& normalized)))
            [(InternLookupFound path-id)
              (let
                [from-state : String
                  (compiler-load-session-state-settled-stdlib-suffix
                    load-state
                    (& normalized)
                    path-id)]
                (if (> (string.string-length (& from-state)) 0)
                  from-state
                  (compiler-load-session-state-settled-stdlib-suffix
                    (& active)
                    (& normalized)
                    path-id)))]
            [(InternLookupMissing) ""])]
        (if (and
          (> (string.string-length (& suffix)) 0)
          (ces.compiler-embedded-stdlib-contains? (string.copy (& suffix))))
          (CompilerLoadSomePath suffix)
          (CompilerLoadNoPath))))))

;; Verify that SOURCE matches the embedded stdlib projection for SUFFIX via
;; retained proof or blanked equivalence, returning the trusted embedded
;; projection text itself so callers never parse untrusted disk bytes under
;; `<embedded-stdlib>:` provenance (#11186).
(define (compiler-load-verified-embedded-projection-for-disk
  [load-state : (& CompilerLoadSessionState)]
  [suffix : (& str)]
  [source : (& str)]) : ces.CompilerEmbeddedStdlibSource
  (match (compiler-load-embedded-stdlib-source (string.copy suffix))
    [(CompilerEmbeddedStdlibSomeSource embedded-text)
      (if (or
        (compiler-load-session-state-stdlib-proof-matches?
          load-state
          suffix
          source
          (& embedded-text))
        (ces.compiler-embedded-stdlib-source-matches-blanked?
          source
          (& embedded-text)))
        (CompilerEmbeddedStdlibSomeSource embedded-text)
        (CompilerEmbeddedStdlibNoSource))]
    [(CompilerEmbeddedStdlibNoSource) (CompilerEmbeddedStdlibNoSource)]))

;; Verify that SOURCE matches the embedded stdlib copy for SUFFIX under CFGS
;; (#11186). When verified, return the trusted embedded source text itself so
;; callers never parse untrusted disk bytes under `<embedded-stdlib>:`
;; provenance: under `--cfg test`, require exact byte equality against the
;; canonical embedded source when available, or fall back to the verified
;; embedded projection on projection-only builds (which carry no canonical
;; view and never parse disk `(test ...)` / `(cfg test ...)` bytes); outside
;; `--cfg test`, verify blanked equivalence and return the embedded projection
;; text directly.
(define (compiler-load-verified-embedded-source-for-cfg
  [load-state : (& CompilerLoadSessionState)]
  [suffix : (& str)]
  [source : (& str)]
  [cfgs : sym_i64_env.SymI64Env]) : ces.CompilerEmbeddedStdlibSource
  (let
    [test-cfg? : bool
      (match (ci.intern-lookup "test")
        [(InternLookupFound test-id)
          (cfg_core.compiler-cfg-enabled? cfgs test-id)]
        [(InternLookupMissing) false])]
    (if test-cfg?
      (match (ces.compiler-embedded-stdlib-lookup-view
        (string.copy suffix)
        true)
        [(CompilerEmbeddedStdlibSomeSource expected)
          (if (string.eq source (& expected))
            (CompilerEmbeddedStdlibSomeSource expected)
            (CompilerEmbeddedStdlibNoSource))]
        [(CompilerEmbeddedStdlibNoSource)
          (compiler-load-verified-embedded-projection-for-disk
            load-state
            suffix
            source)])
      (compiler-load-verified-embedded-projection-for-disk
        load-state
        suffix
        source))))

(define (compiler-load-stamp-verified-stdlib-disk-result-id
  [load-state : (& CompilerLoadSessionState)]
  [result : ResultCompilerLoadWithPaths]
  [from-id : i64]
  [path : (& str)]
  [verified-suffix : (& CompilerLoadMaybePath)]) : ResultCompilerLoadWithPaths
  (match verified-suffix
    [(CompilerLoadSomePath suffix)
      (let
        [logical : String (str_cat.str-cat "stdlib/" suffix)]
        [active : CompilerLoadSessionState
          (compiler-load-serial-test-session-state)]
        (compiler-load-session-state-note-stdlib-origin!
          load-state
          (& logical)
          false)
        (compiler-load-session-state-note-stdlib-origin!
          (& active)
          (& logical)
          false)
        (compiler-load-stamp-result-provenance-id
          result
          from-id
          path
          (& (compiler-load-embedded-stdlib-provenance-path (& logical)))))]
    [(CompilerLoadNoPath) result]))

(define (compiler-load-stamp-verified-stdlib-disk-result
  [load-state : (& CompilerLoadSessionState)]
  [result : ResultCompilerLoadWithPaths]
  [path : (& str)]
  [verified-suffix : (& CompilerLoadMaybePath)]) : ResultCompilerLoadWithPaths
  (compiler-load-stamp-verified-stdlib-disk-result-id
    load-state
    result
    (compiler-load-source-path-id path)
    path
    verified-suffix))

;: Record that the stdlib module SUFFIX, interned as SUFFIX-ID, was read from
;: DISK-PATH. Every stdlib module resolution notes its module here, so the
;: name identity does not depend on how the root is spelled relative to the
;: cwd. A path already spelled `stdlib/<suffix>` is its own canonical form and
;: is not mapped, so the table stays empty unless a root lies elsewhere. A
;: suffix names one file per session: when a second file claims it, neither
;: file takes the shared name, and both keep their path-derived names.
(define (compiler-load-session-state-note-stdlib-path!
  [state : (& CompilerLoadSessionState)]
  [suffix-id : i64]
  [suffix : String]
  [disk-path : (& str)]) : unit
  (let
    [path : String (compiler-load-normalize-path disk-path)]
    [identity? : bool (string.eq path (str_cat.str-cat "stdlib/" suffix))]
    [path-id : i64
      (compiler-load-session-state-intern
        (owned_view.compiler-owned-reference-shared-view state)
        path)]
    [claims : sym_i64_env.SymI64Env
      (array-ref state.embedded-stdlib-provenance.suffix-claims 0)]
    [paths : sym_i64_env.SymI64Env
      (array-ref state.embedded-stdlib-provenance.canonical-paths 0)]
    [claimant : i64 (sym_i64_env.sym-i64-lookup-id-or (& claims) suffix-id -1)]
    (in-arena
      (unsafe
        (arena.from-raw-handle
          (compiler-load-session-state-embedded-provenance-arena state)))
      (if (< claimant 0)
        (begin
          (owned_view.compiler-owned-cell-set!
            state.embedded-stdlib-provenance.suffix-claims
            0
            (sym_i64_env.sym-i64-bind-id claims suffix-id path-id))
          (if identity?
            unit
            (owned_view.compiler-owned-cell-set!
              state.embedded-stdlib-provenance.canonical-paths
              0
              (sym_i64_env.sym-i64-bind-id paths path-id suffix-id))))
        (if (or
          (= claimant path-id)
          (= (sym_i64_env.sym-i64-lookup-id-or (& paths) path-id 0) -1))
          unit
          (owned_view.compiler-owned-cell-set!
            state.embedded-stdlib-provenance.canonical-paths
            0
            (sym_i64_env.sym-i64-bind-id
              (sym_i64_env.sym-i64-bind-id paths claimant -1)
              path-id
              -1)))))))

;: The name identity of the module read from PATH: `stdlib/<suffix>` when a
;: stdlib root resolved it, else PATH itself. The path keeps naming the real
;: file everywhere else, for diagnostics and reads. The lookup does not intern.
;: Lowering asks once per declaration, so the table is read in place rather
;: than through a copy of the whole session. Ids are the active interner's;
;: the driver installs the session's own table as the active one.
(define (compiler-load-canonical-stdlib-path [path : String]) : String
  (let
    [paths : sym_i64_env.SymI64Env
      (array-ref
        (unsafe
          (ptr-read
            (ptr-addr-of
              compiler-load-active-session-state.embedded-stdlib-provenance.canonical-paths)))
        0)]
    (if (< paths.head 0)
      path
      (match (ci.intern-lookup (compiler-load-normalize-path (& path)))
        [(InternLookupFound path-id)
          (let
            [suffix-id : i64
              (sym_i64_env.sym-i64-lookup-id-or (& paths) path-id -1)]
            (if (< suffix-id 0)
              path
              (str_cat.str-cat "stdlib/" (ci.intern-str suffix-id))))]
        [(InternLookupMissing) path]))))

;: The file this session read the prelude displayed at PATH from. A prelude
;: keeps its canonical path whichever root supplied it, so source-quoting routes
;: ask here rather than opening that spelling in the working directory. Any
;: other path, and a prelude no root supplied, comes back unchanged. An entry,
;: import or include can also read a working-directory file at that path, so a
;: load failure is the configured prelude's only when that prelude's own load
;: failed. Later diagnostics can only be the prelude's: those files' declarations
;: are dropped against it.
(define (compiler-load-prelude-diagnostic-source-path
  [path : (& path str)]
  [load-failure? : bool]
  [secondary? : bool]) : String
  (if (compiler-load-prelude-importer? path)
    (match (ci.intern-lookup
      (compiler-load-stdlib-suffix (& (compiler-load-normalize-path path))))
      [(InternLookupFound suffix-id)
        (let
          [claims : sym_i64_env.SymI64Env
            (array-ref
              (unsafe
                (ptr-read
                  (ptr-addr-of
                    compiler-load-active-session-state.embedded-stdlib-provenance.suffix-claims)))
              0)]
          [failure : CompilerLoadPreludeFailure
            (array-ref
              (unsafe
                (ptr-read
                  (ptr-addr-of
                    compiler-load-active-session-state.embedded-stdlib-provenance.prelude-failure)))
              0)]
          [claim : i64
            (sym_i64_env.sym-i64-lookup-id-or (& claims) suffix-id -1)]
          ;; A transitive load failure still quotes its configured importer.
          ;; Its primary may name a working-directory file at a prelude path.
          [from-prelude? : bool
            (and
              (= failure.suffix-id suffix-id)
              (or secondary? failure.primary?))]
          (if (or (< claim 0) (and load-failure? (not from-prelude?)))
            (string.copy path)
            (ci.intern-str claim)))]
      [(InternLookupMissing) (string.copy path)])
    (string.copy path)))

(define (compiler-load-prelude-source-path
  [path : (& path str)]
  [load-failure? : bool]) : String
  (compiler-load-prelude-diagnostic-source-path path load-failure? false))

(define (compiler-load-note-prelude-load-result
  [path : (& path str)]
  [result : ResultCompilerLoadWithPaths]) : ResultCompilerLoadWithPaths
  (match result
    [(Ok decls paths modules seen) (Ok decls paths modules seen)]
    [(Err diag)
      (match (ci.intern-lookup (compiler-load-stdlib-suffix (string.copy path)))
        [(InternLookupFound suffix-id)
          (let
            [failed : (__tl_dyn-array CompilerLoadPreludeFailure)
              (unsafe
                (ptr-read
                  (ptr-addr-of
                    compiler-load-active-session-state.embedded-stdlib-provenance.prelude-failure)))]
            (set!
              (array-ref failed 0)
              (CompilerLoadPreludeFailure
                suffix-id
                (string.eq
                  (cdiag.compiler-diagnostic-path (& (deref diag)))
                  path))))]
        [(InternLookupMissing) unit])
      (Err diag)]))

(define (compiler-load-note-embedded-equivalent-if-matching!
  [suffix : String]
  [disk-path : (& str)]) : unit
  (compiler-load-session-state-note-embedded-equivalent-if-matching!
    (& (compiler-load-active-session-state-shared-view))
    suffix
    disk-path))

(define (compiler-load-session-note-embedded-stdlib-source!) : unit
  (compiler-load-session-state-note-embedded-stdlib-source!
    (& compiler-load-active-session-state)))

(define (compiler-load-session-reset-pools!) : unit
  (parser.compiler-parse-decl-origin-cache-reset!)
  ;; Reset pools end every load whose programs they held.
  (compiler-load-session-state-load-resolution-end!
    (& compiler-load-active-session-state))
  ;; Global resets do not own the previously installed context cells. Detach
  ;; before truncating so stale scratch-owned cells are not updated.
  (ast.ast-node-pool-active-context-clear!)
  (compiler-load-surface-summaries-reset!)
  (compiler-load-lazy-qualified-observer-reset!)
  (set!
    (array-ref
      (__tl-project-field
        compiler-load-active-session-state
        surface-summary-load-depth)
      0)
    0)
  (if (compiler-load-session-cache-enabled?)
    (begin
      ;; Cached programs below the floor go back to their parsed form (#8757).
      (ast.ast-node-protected-restore!)
      (ast.ast-node-pool-reset-to! (compiler-load-session-ast-floor-value))
      (ast.ty-node-pool-reset-to! (compiler-load-session-ty-floor-value)))
    (begin
      ;; Standalone sessions own no cached AST whose cold parse sidecars must
      ;; survive. Clear the spanned reader pool before their arena is retired,
      ;; matching compiler-load-session-state-reset-pools-with-pools! below.
      (reader.sp-node-pool-reset!)
      (ast.ast-node-protected-floor-set! 0)
      (ast.ast-node-pool-reset!)
      (ast.ty-node-pool-reset!))))

(define (compiler-load-session-reset-pools-to-reader-floor!
  [start : CompilerLoadReaderFloor]) : unit
  ;; Call only after the default parser's reader-backed results have been
  ;; consumed. Mid-check resets can occur inside lint with an outer tree live.
  (compiler-load-session-reset-pools!)
  (let
    [floor : CompilerLoadReaderFloor
      (if (and
        (> compiler-load-edit-owner 0)
        (!= start.publication compiler-load-reader-publication))
        compiler-load-edit-reader-floor
        start)]
    (when
      (and
        (compiler-load-session-cache-enabled?)
        (= compiler-load-reader-publication floor.publication)
        (= (reader.sp-node-pool-reset-generation-value) floor.reader-generation)
        (>= (reader.sp-node-pool-len) floor.rows))
      (let
        [storage : i64
          (parser.compiler-parse-origin-storage
            (parser.compiler-parse-control-from-cfg (sym_i64_env.sym-i64-empty)))]
        [now : parser.CompilerParseOriginCheckpoint
          (parser.compiler-parse-origin-checkpoint storage)]
        (when
          (and
            (=
              (parser.compiler-parse-origin-word storage 1)
              floor.origin-generation)
            (>= now.occurrences floor.origins.occurrences)
            (>= now.runs floor.origins.runs)
            (>= now.wide-spans floor.origins.wide-spans))
          (parser.compiler-parse-origin-rollback! storage floor.origins)
          (reader.sp-node-pool-truncate! floor.rows)
          (return unit))))
    ;; Sidecars still visible after a generation switch can carry slot keys
    ;; into this edit. Keep their addresses until the session is retired.
    (when
      (> compiler-load-edit-owner 0)
      (set! compiler-load-edit-can-rewind false))))

(define (compiler-load-session-state-reset-pools-with-pools!
  [state : CompilerLoadSessionState]
  [pools : ast.AstNodePoolContext]) : unit
  (parser.compiler-parse-decl-origin-cache-reset!)
  (compiler-load-session-state-load-resolution-end! (& state))
  (compiler-load-session-state-surface-summaries-reset! (& state))
  (compiler-load-session-state-lazy-qualified-observer-reset! (&mut state))
  (set! (array-ref state.surface-summary-load-depth 0) 0)
  (if (compiler-load-session-state-cache-enabled? state)
    (begin
      ;; Cached programs below the floor go back to their parsed form (#8757).
      (ast.ast-node-protected-restore!)
      (ast.ast-node-pool-context-reset-to!
        pools
        (compiler-load-session-state-ast-floor-value state)
        (compiler-load-session-state-ty-floor-value state)))
    (begin
      (reader.sp-node-pool-reset!)
      (ast.ast-node-protected-floor-set! 0)
      (ast.ast-node-pool-context-reset-to! pools 0 0))))

(define (compiler-load-session-reset-interns!) : unit
  (compiler-load-session-state-embedded-provenance-reset!
    (& compiler-load-active-session-state))
  (compiler-load-surface-summaries-reset!)
  (compiler-load-lazy-qualified-observer-reset!)
  (set!
    (array-ref
      (__tl-project-field
        compiler-load-active-session-state
        surface-summary-load-depth)
      0)
    0)
  (if (compiler-load-session-cache-enabled?)
    (begin
      (ci.intern-reset-to! (compiler-load-session-intern-floor-value))
      (ci.intern-persistent-arena-reset-to-floor!))
    (ci.intern-reset!)))

(define (compiler-load-session-state-reset-interns-with-state!
  [load-state : CompilerLoadSessionState]
  [intern-state : (&mut intern-state ci.InternCompatState)]) : unit
  (compiler-load-session-state-embedded-provenance-reset! (& load-state))
  (compiler-load-session-state-surface-summaries-reset! (& load-state))
  (compiler-load-session-state-lazy-qualified-observer-reset! (&mut load-state))
  (set! (array-ref load-state.surface-summary-load-depth 0) 0)
  (if (compiler-load-session-state-cache-enabled? load-state)
    (begin
      (ci.intern-compat-state-reset-to!
        intern-state
        (compiler-load-session-state-intern-floor-value load-state))
      (ci.intern-compat-state-persistent-arena-reset-to-floor! intern-state))
    (ci.intern-compat-state-reset! intern-state)))

(define (compiler-load-session-state-runtime-prelude-cache-fill!
  [state : (& state CompilerLoadSessionState)]
  [index : i64]) : unit
  (unless
    (>= index compiler-load-runtime-prelude-cache-capacity)
    (owned_view.compiler-owned-cell-set!
      state.runtime-prelude-cache
      index
      (CompilerLoadPreludeCacheEmpty))
    (compiler-load-session-state-runtime-prelude-cache-fill! state (+ index 1))))

(define (compiler-load-session-state-runtime-prelude-cache-clear!
  [state : CompilerLoadSessionState]) : unit
  (compiler-load-session-state-runtime-prelude-cache-fill! state 0)
  (set! (array-ref state.runtime-prelude-cache-ready 0) true))

(define (compiler-load-runtime-prelude-cache-clear!) : unit
  (compiler-load-session-state-runtime-prelude-cache-clear!
    (compiler-load-active-session-state-shared-view)))

(define (compiler-load-session-state-runtime-prelude-cache-ensure!
  [state : CompilerLoadSessionState]) : unit
  (if (array-ref state.runtime-prelude-cache-ready 0)
    unit
    (compiler-load-session-state-runtime-prelude-cache-clear! state)))

(define (compiler-load-intern-id-seq-equal?
  [left : (& left CompilerLoadInternIdSeq)]
  [right : (& right CompilerLoadInternIdSeq)]) : bool
  (let
    [count : i64 left.len]
    [same : bool (= count right.len)]
    [index : i64 0]
    (while (and same (< index count))
      (set! same (= (array-ref left.slots index) (array-ref right.slots index)))
      (+= index 1))
    same))

;; The copy runs under whichever arena the caller made current, so the cached
;; key's ids land in the same long-lived arena the cons spine used to.
(define (compiler-load-intern-id-seq-copy [ids : (& CompilerLoadInternIdSeq)]) : CompilerLoadInternIdSeq
  (let
    [count : i64 ids.len]
    [slots : (__tl_dyn-array i64) (__tl_make-array i64 count)]
    (for [index (iterator.range 0 count)]
      (set! (array-ref slots index) (array-ref ids.slots index)))
    (CompilerLoadInternIdSeq slots count)))

(define (compiler-load-prelude-cache-key-equal?
  [left : (& left CompilerLoadPreludeCacheKey)]
  [right : (& right CompilerLoadPreludeCacheKey)]) : bool
  (and
    (compiler-load-intern-id-seq-equal? left.root-ids right.root-ids)
    (compiler-load-cfg-key-equal? left.cfgs right.cfgs)))

(define (compiler-load-prelude-cache-key-copy
  [key : CompilerLoadPreludeCacheKey]) : CompilerLoadPreludeCacheKey
  (CompilerLoadPreludeCacheKey
    (compiler-load-intern-id-seq-copy (& key.root-ids))
    (compiler-load-cfg-key-copy key.cfgs)))

(define (compiler-load-session-state-runtime-prelude-cache-lookup-from
  [state : (& CompilerLoadSessionState)]
  [key : (& key CompilerLoadPreludeCacheKey)]) : CompilerLoadPreludeCacheLookup
  (for [index (iterator.range 0 compiler-load-runtime-prelude-cache-capacity)]
    (match (& (array-ref state.runtime-prelude-cache index))
      [(CompilerLoadPreludeCacheEmpty) (break)]
      [(CompilerLoadPreludeCacheFull slot-key decls paths modules seen)
        (when
          (compiler-load-prelude-cache-key-equal? slot-key key)
          (compiler-load-session-state-note-embedded-stdlib-paths! state paths)
          (return
            (CompilerLoadPreludeCacheHit
              (ast.clone-ast-decl-list decls)
              (ast.clone-ast-decl-path-list paths)
              (ast.clone-ast-decl-module-list modules)
              seen)))]))
  (CompilerLoadPreludeCacheMiss))

(define (compiler-load-session-state-runtime-prelude-cache-lookup
  [state : (& CompilerLoadSessionState)]
  [key : (& key CompilerLoadPreludeCacheKey)]) : CompilerLoadPreludeCacheLookup
  (compiler-load-session-state-runtime-prelude-cache-ensure!
    (owned_view.compiler-owned-reference-shared-view state))
  (compiler-load-session-state-runtime-prelude-cache-lookup-from state key))

(define (compiler-load-session-state-runtime-prelude-cache-store-at
  [state : (& state CompilerLoadSessionState)]
  [key : CompilerLoadPreludeCacheKey]
  [decls : ast.AstDeclList]
  [paths : ast.AstDeclPathList]
  [modules : ast.AstDeclModuleList]
  [seen : sym_i64_env.SymI64Env]) : bool
  (for [index (iterator.range 0 compiler-load-runtime-prelude-cache-capacity)]
    (let
      [store? : bool
        (match (& (array-ref state.runtime-prelude-cache index))
          [(CompilerLoadPreludeCacheEmpty) true]
          [(CompilerLoadPreludeCacheFull slot-key _ _ _ _)
            (compiler-load-prelude-cache-key-equal? slot-key (& key))])]
      (when
        store?
        (owned_view.compiler-owned-cell-set!
          state.runtime-prelude-cache
          index
          (CompilerLoadPreludeCacheFull key decls paths modules seen))
        (return true))))
  false)

(define (compiler-load-session-state-runtime-prelude-cache-store
  [state : (& CompilerLoadSessionState)]
  [key : (& CompilerLoadPreludeCacheKey)]
  [decls : (& ast.AstDeclList)]
  [paths : (& ast.AstDeclPathList)]
  [modules : (& ast.AstDeclModuleList)]
  [seen : sym_i64_env.SymI64Env]) : unit
  (compiler-load-session-state-runtime-prelude-cache-ensure!
    (owned_view.compiler-owned-reference-shared-view state))
  (when
    (compiler-load-session-state-runtime-prelude-cache-store-at
      state
      (owned_view.compiler-owned-reference-shared-view key)
      (owned_view.compiler-owned-reference-shared-view decls)
      (owned_view.compiler-owned-reference-shared-view paths)
      (owned_view.compiler-owned-reference-shared-view modules)
      seen)
    (compiler-load-session-state-note-persistent! state)))

(define (compiler-load-session-state-runtime-prelude-cache-store-with-pools
  [state : (& CompilerLoadSessionState)]
  [key : (& CompilerLoadPreludeCacheKey)]
  [decls : (& ast.AstDeclList)]
  [paths : (& ast.AstDeclPathList)]
  [modules : (& ast.AstDeclModuleList)]
  [seen : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]) : unit
  (compiler-load-session-state-runtime-prelude-cache-ensure!
    (owned_view.compiler-owned-reference-shared-view state))
  (when
    (compiler-load-session-state-runtime-prelude-cache-store-at
      state
      (owned_view.compiler-owned-reference-shared-view key)
      (owned_view.compiler-owned-reference-shared-view decls)
      (owned_view.compiler-owned-reference-shared-view paths)
      (owned_view.compiler-owned-reference-shared-view modules)
      seen)
    (compiler-load-session-state-note-persistent-with-pools! state pools)))

(define (compiler-load-root-cache-ids-from
  [roots : (& roots svec.Vec)]
  [index : i64]
  [count : i64]) : CompilerLoadInternIdSeq
  (let
    [len : i64
      (if (< index count)
        (- count index)
        0)]
    [slots : (__tl_dyn-array i64) (__tl_make-array i64 len)]
    (for [cursor (iterator.range 0 len)]
      (let
        [root : String
          (compiler-load-normalize-path (svec.get roots (+ index cursor) ""))]
        (set! (array-ref slots cursor) (compiler-load-source-path-id root))))
    (CompilerLoadInternIdSeq slots len)))

(define (compiler-load-session-state-runtime-prelude-cache-key
  [state : CompilerLoadSessionState]
  [stdlib-roots : (& svec.Vec)]
  [cfgs : sym_i64_env.SymI64Env]) : CompilerLoadPreludeCacheKey
  (compiler-load-session-state-note-configured-stdlib-roots!
    (& state)
    stdlib-roots)
  (let
    [effective-roots : svec.Vec
      (compiler-load-roots-with-env
        (owned_view.compiler-owned-reference-shared-view stdlib-roots))]
    [root-ids : CompilerLoadInternIdSeq
      (compiler-load-root-cache-ids-from
        effective-roots
        0
        (svec.len (& effective-roots)))]
    [_persist-root-ids : unit
      (compiler-load-session-state-note-persistent-interns! state)]
    (CompilerLoadPreludeCacheKey root-ids cfgs)))

(define (compiler-load-runtime-prelude-cache-key
  [stdlib-roots : (& svec.Vec)]
  [cfgs : sym_i64_env.SymI64Env]) : CompilerLoadPreludeCacheKey
  (compiler-load-session-state-runtime-prelude-cache-key
    (compiler-load-active-session-state-shared-view)
    stdlib-roots
    cfgs))

(define (compiler-load-roots-cache-key-from
  [roots : (& roots svec.Vec)]
  [index : i64]
  [count : i64]
  [out : String]) : String
  (if (>= index count)
    out
    (let
      [root : String (svec.get roots index "")]
      (compiler-load-roots-cache-key-from
        roots
        (+ index 1)
        count
        (str_cat.str-cat
          out
          (string.int->string (string.string-length root))
          ":"
          root
          ";")))))

(define (compiler-load-roots-cache-key [roots : (& roots svec.Vec)]) : String
  (compiler-load-roots-cache-key-from roots 0 (svec.len roots) ""))

(define (compiler-load-cfg-cache-key-from
  [cfgs : sym_i64_env.SymI64Env]
  [out : String]) : String
  (match (sym_i64_env.sym-i64-view cfgs)
    [(SymI64ViewNil) out]
    [(SymI64ViewBind key value rest)
      (if (< key 0)
        (compiler-load-cfg-cache-key-from rest out)
        (compiler-load-cfg-cache-key-from
          rest
          (str_cat.str-cat
            out
            (cfg_core.compiler-cfg-key-name key)
            "="
            (string.int->string value)
            ";")))]))

(define (compiler-load-cfg-cache-key [cfgs : sym_i64_env.SymI64Env]) : String
  (compiler-load-cfg-cache-key-from cfgs ""))

(define (compiler-load-prelude-cache-key
  [kind : String]
  [stdlib-roots : (& svec.Vec)]
  [cfgs : sym_i64_env.SymI64Env]) : String
  (let
    [effective-roots : svec.Vec
      (compiler-load-roots-with-env
        (owned_view.compiler-owned-reference-shared-view stdlib-roots))]
    (str_cat.str-cat
      kind
      "|roots:"
      (compiler-load-roots-cache-key effective-roots)
      "|cfg:"
      (compiler-load-cfg-cache-key cfgs))))

(define (compiler-load-session-state-program-cache-key-id
  [state : CompilerLoadSessionState]
  [kind : CompilerLoadProgramSourceKind]
  [path-id : i64]
  [cfgs : sym_i64_env.SymI64Env]) : CompilerLoadProgramCacheKey
  (let
    [_persist-path-id : unit
      (compiler-load-session-state-note-persistent-interns! state)]
    (CompilerLoadProgramCacheKey kind path-id cfgs)))

(define (compiler-load-program-cache-key-id
  [kind : CompilerLoadProgramSourceKind]
  [path-id : i64]
  [cfgs : sym_i64_env.SymI64Env]) : CompilerLoadProgramCacheKey
  (compiler-load-session-state-program-cache-key-id
    (compiler-load-active-session-state-shared-view)
    kind
    path-id
    cfgs))

(define (compiler-load-char-code-at [text : (& text str)] [idx : i64]) : i64
  (cast (string.string-ref text idx) : i64))

(define (compiler-load-path-separator? [c : char]) : bool
  (fs.path-separator? c))

(define (compiler-load-absolute-path? [path : (& path str)]) : bool
  (fs.path-absolute? path))

(define (compiler-load-dirname [path : (& path str)]) : String
  (let
    [n : i64 (string.string-length path)]
    [last : i64 -1]
    (for [i (iterator.range 0 n)]
      (if (compiler-load-path-separator? (string.string-ref path i))
        (set! last i)
        (set! last last)))
    (if (< last 0)
      ""
      (string.substring path 0 (+ last 1)))))

(define (compiler-load-join-import-path
  [importer-path : (& str)]
  [import-path : String]) : String
  (if (compiler-load-absolute-path? import-path)
    import-path
    (str_cat.str-cat (compiler-load-dirname importer-path) import-path)))

(define (compiler-load-normalize-path [path : (& path str)]) : String
  (fs.path-normalize path))

(define (compiler-load-safe-relative? [path : (& path str)]) : bool
  (fs.path-safe-relative? path))

(define (compiler-load-string-prefix-at?
  [text : (& text str)]
  [prefix : (& prefix str)]
  [start : i64]) : bool
  (let
    [text-len : i64 (string.string-length text)]
    [prefix-len : i64 (string.string-length prefix)]
    (if (< start 0)
      false
      (if (> (+ start prefix-len) text-len)
        false
        (let
          [i : i64 0]
          [ok : bool true]
          (while ok
            (if (< i prefix-len)
              (if (=
                (compiler-load-char-code-at text (+ start i))
                (compiler-load-char-code-at prefix i))
                (+= i 1)
                (set! ok false))
              (set! ok false)))
          (= i prefix-len))))))

(define (compiler-load-string-contains-from?
  [text : (& text str)]
  [needle : (& needle str)]
  [start : i64]) : bool
  (let
    [text-len : i64 (string.string-length text)]
    [needle-len : i64 (string.string-length needle)]
    [i : i64 start]
    [found : bool false]
    (while (and (not found) (<= (+ i needle-len) text-len))
      (if (compiler-load-string-prefix-at? text needle i)
        (set! found true)
        (+= i 1)))
    found))

(define (compiler-load-string-contains?
  [text : (& text str)]
  [needle : (& needle str)]) : bool
  (compiler-load-string-contains-from? text needle 0))

(define (compiler-load-session-state-lazy-import-mode-enabled?
  [state : (& CompilerLoadSessionState)]) : bool
  (array-ref state.cache-enabled 2))

(define (compiler-load-session-state-lazy-import-mode-set-enabled!
  [state : CompilerLoadSessionState]
  [enabled : bool]) : unit
  (set! (array-ref state.cache-enabled 2) enabled))

(define (compiler-load-session-state-lazy-imports-enabled?
  [state : (& CompilerLoadSessionState)]) : bool
  (and
    (compiler-load-session-state-lazy-import-mode-enabled? state)
    state.invocation-paths.lazy-imports))

(define (compiler-load-prelude-importer? [path : (& str)]) : bool
  (let
    [normalized : String (compiler-load-normalize-path path)]
    (or
      (string.eq normalized "stdlib/runtime.tl")
      (string.eq normalized compiler-load-core-macro-prelude-path))))

(define (compiler-load-stdlib-import? [path : (& path str)]) : bool
  (or
    (compiler-load-string-prefix-at? path "stdlib/" 0)
    (compiler-load-string-prefix-at? path "stdlib\\" 0)))

(define (compiler-load-stdlib-test-import? [path : (& path str)]) : bool
  (or
    (compiler-load-string-prefix-at? path "stdlib/tests/" 0)
    (compiler-load-string-prefix-at? path "stdlib\\tests\\" 0)))

(define (compiler-load-stdlib-source-module-import? [path : (& path str)]) : bool
  (and
    (compiler-load-stdlib-import? path)
    (not (compiler-load-stdlib-test-import? path))))

(define (compiler-load-stdlib-suffix [path : (& path str)]) : String
  (string.substring path 7 (- (string.string-length path) 7)))

(define (compiler-load-join-root-path [root : String] [suffix : String]) : String
  (let
    [n : i64 (string.string-length root)]
    (if (= n 0)
      suffix
      (let
        [last : char (string.string-ref root (- n 1))]
        (if (compiler-load-path-separator? last)
          (str_cat.str-cat root suffix)
          (str_cat.str-cat root "/" suffix))))))

;; Resolved git checkouts may live under a machine-local cache directory.
(define (compiler-load-dependency-root [manifest-dir : String] [path : String]) : String
  (if (compiler-load-absolute-path? (& path))
    path
    (compiler-load-join-root-path manifest-dir path)))

(define (compiler-load-string-vec-push-copy [roots : svec.Vec] [root : String]) : svec.Vec
  (let
    [next-roots : svec.Vec roots]
    (svec.push-ref! (&mut next-roots) root)
    next-roots))

(define (compiler-load-roots-with-fallback
  [roots : svec.Vec]
  [fallback : (& str)]) : svec.Vec
  (if (or
    (= (string.string-length fallback) 0)
    (svec.contains? (& roots) fallback))
    roots
    (compiler-load-string-vec-push-copy roots (string.copy fallback))))

(define (compiler-load-roots-with-env [roots : svec.Vec]) : svec.Vec
  (compiler-load-roots-with-fallback
    roots
    (& compiler-load-active-session-state.invocation-paths.stdlib-fallback)))

(define (compiler-load-stdlib-root-configured? [roots : (& svec.Vec)]) : bool
  (let
    [effective-roots : svec.Vec
      (compiler-load-roots-with-env
        (owned_view.compiler-owned-reference-shared-view roots))]
    (> (svec.len (& effective-roots)) 0)))

(define (compiler-load-cache-root-prefix [root : (& str)]) : String
  (compiler-load-join-root-path (compiler-load-normalize-path root) ""))

(define (compiler-load-cache-path-under-root?
  [normalized-path : (& normalized-path str)]
  [root : (& str)]) : bool
  (if (= (string.string-length root) 0)
    false
    (compiler-load-string-prefix-at?
      normalized-path
      (compiler-load-cache-root-prefix root)
      0)))

(define (compiler-load-path-under-roots-from?
  [normalized-path : (& normalized-path str)]
  [roots : (& svec.Vec)]
  [count : i64]) : bool
  (for [index (iterator.range 0 count)]
    (when
      (compiler-load-cache-path-under-root?
        normalized-path
        (& (svec.get roots index "")))
      (return true)))
  false)

(define (compiler-load-session-file-cacheable?
  [_path : (& str)]
  [_stdlib-roots : (& _stdlib-roots svec.Vec)]) : bool
  ;; Entry files opt out before this helper. Resolved import files are safe to
  ;; cache by path + cfg, including local and package-owned modules. Lexical
  ;; normalization always produces a non-empty spelling (`"."` for empty
  ;; input), so normalizing only to test the result length was vacuous.
  true)

(define (compiler-load-session-file-cache-immediate?
  [path : (& str)]
  [stdlib-roots : (& svec.Vec)]) : bool
  (let
    [normalized : String (compiler-load-normalize-path path)]
    (if (compiler-load-stdlib-import? normalized)
      true
      (let
        [effective-roots : svec.Vec
          (compiler-load-roots-with-env
            (owned_view.compiler-owned-reference-shared-view stdlib-roots))]
        (compiler-load-path-under-roots-from?
          normalized
          (& effective-roots)
          (svec.len (& effective-roots)))))))

(define (compiler-load-root-source-path
  [root : (& str)]
  [suffix : (& str)]
  [candidate : String]
  [paths : (& cli_option.CompilerInvocationPaths)]) : String
  ;; Retain the first CLI spelling of the selected physical root. A relative
  ;; source path can be reopened only from the directory that bound it.
  (when
    (fs.path-absolute? root)
    (for [i (iterator.range 0 (svec.len (& paths.stdlib-root-spellings)))]
      (let
        [spelling : String (svec.get (& paths.stdlib-root-spellings) i "")]
        (when
          (string.eq
            root
            (cli_option.compiler-invocation-path (& spelling) (& paths.cwd)))
          (if (or
            (fs.path-absolute? (& spelling))
            (not (string.eq (& paths.cwd) (fs.current-dir))))
            (return candidate)
            (return
              (compiler-load-join-root-path spelling (string.copy suffix))))))))
  candidate)

(define (compiler-load-resolve-stdlib-root-raw
  [suffix : (& str)]
  [roots : (& svec.Vec)]) : CompilerLoadRootPath
  (when
    (compiler-load-safe-relative? suffix)
    (for [i (iterator.range 0 (svec.len roots))]
      (let
        [root : String (svec.get roots i "")]
        [candidate : String
          (compiler-load-join-root-path
            (string.copy (& root))
            (string.copy suffix))]
        [probe : io.ResultIoBool (io.try-file-exists? (& candidate))]
        (match probe
          [(OkIoBool false) unit]
          [_
            (let
              [source-path : String
                (compiler-load-root-source-path
                  (& root)
                  suffix
                  candidate
                  (& compiler-load-active-session-state.invocation-paths))]
              ;; A failed probe reserves this candidate just like a hit.
              (return
                (match probe
                  [(ErrIoBool _) (RootProbeFailed source-path)]
                  [_ (RootFound source-path)])))]))))
  (RootAbsent))

(define (compiler-load-resolve-stdlib-root
  [suffix : (& str)]
  [roots : (& svec.Vec)]) : CompilerLoadRootPath
  (compiler-load-session-state-note-configured-stdlib-roots!
    (& compiler-load-active-session-state)
    roots)
  (compiler-load-resolve-stdlib-root-raw
    suffix
    (&
      (compiler-load-roots-with-env
        (owned_view.compiler-owned-reference-shared-view roots)))))

(define (compiler-load-embedded-stdlib-source [suffix : String]) : ces.CompilerEmbeddedStdlibSource
  (if (compiler-load-safe-relative? suffix)
    (ces.compiler-embedded-stdlib-lookup suffix)
    (CompilerEmbeddedStdlibNoSource)))

;; Whether the embedded stdlib has `suffix`, under the same guard as
;; `compiler-load-embedded-stdlib-source` but without decoding it.
(define (compiler-load-embedded-stdlib-contains? [suffix : String]) : bool
  (if (compiler-load-safe-relative? suffix)
    (ces.compiler-embedded-stdlib-contains? suffix)
    false))

(define (compiler-load-embedded-stdlib-path [suffix : String]) : CompilerLoadMaybePath
  (if (compiler-load-embedded-stdlib-contains? (string.copy suffix))
    (CompilerLoadSomePath (str_cat.str-cat "stdlib/" suffix))
    (CompilerLoadNoPath)))

(define (compiler-load-embedded-stdlib-source-for-path [path : (& str)]) : ces.CompilerEmbeddedStdlibSource
  (if (compiler-load-stdlib-import? path)
    (compiler-load-embedded-stdlib-source (compiler-load-stdlib-suffix path))
    (CompilerEmbeddedStdlibNoSource)))

(define (compiler-load-embedded-stdlib-contains-path? [path : (& str)]) : bool
  (if (compiler-load-stdlib-import? path)
    (compiler-load-embedded-stdlib-contains? (compiler-load-stdlib-suffix path))
    false))

(define (compiler-load-resolve-import-with-roots
  [importer-path : (& str)]
  [import-path : String]
  [stdlib-roots : (& svec.Vec)]) : String
  (match (compiler-load-resolve-import-result-with-roots
    (& (string.copy importer-path))
    (string.copy import-path)
    stdlib-roots)
    [(Ok resolved) resolved]
    [_ import-path]))

;; A path spelled `stdlib/...`, whether the importer's relative path names it
;; (an embedded importer's siblings and includes) or the import names it
;; directly, resolves through the stdlib resolver like a dotted stdlib import
;; (#10843).
(define (compiler-load-resolve-ordinary-file-path
  [importer-path : (& str)]
  [import-path : String]
  [stdlib-roots : (& svec.Vec)]) : ResultCompilerLoadFilePath
  (let
    ;; Probe the joined spelling itself: normalizing `dir/..` away first would
    ;; skip a directory the host cannot traverse.
    [joined : String
      (compiler-load-join-import-path
        (& (string.copy importer-path))
        (string.copy import-path))]
    [primary : String (compiler-load-normalize-path (& joined))]
    [import-stdlib? : bool (compiler-load-stdlib-import? (& import-path))]
    ;; A relative path that lands on a `stdlib/...` spelling (an embedded
    ;; importer's sibling or include) names that stdlib path.
    [primary-stdlib? : bool
      (and (not import-stdlib?) (compiler-load-stdlib-import? (& primary)))]
    [primary-exists? : bool
      (and
        (not primary-stdlib?)
        (match (io.try-file-exists? (& joined))
          [(OkIoBool exists) exists]
          [(ErrIoBool _) (return (Err joined))]))]
    (cond
      [primary-exists? (Ok primary)]
      [(or primary-stdlib? import-stdlib?)
        (let
          [module-path : String
            (if primary-stdlib?
              (string.copy primary)
              (compiler-load-normalize-path (& import-path)))]
          (match (compiler-load-resolve-stdlib-module-path-probing
            importer-path
            (string.copy module-path)
            stdlib-roots
            (compiler-load-local-stdlib-tree-or-cwd))
            [(Ok resolved)
              ;; Nothing supplies the module: keep the importer-relative
              ;; spelling for the read diagnostic.
              (if (and
                (not primary-stdlib?)
                (string.eq resolved module-path)
                (match (compiler-load-session-state-resolved-source
                  (& compiler-load-active-session-state)
                  (& resolved))
                  [(ResolvedUnknown) true]
                  [_ false]))
                (Ok primary)
                (Ok (compiler-load-normalize-path (& resolved))))]
            [(Err unreadable) (Err unreadable)]
            [(ManifestError diag) (ManifestError diag)]))]
      [else (Ok primary)])))

(define (compiler-load-resolve-import-result-with-roots
  [importer-path : (& str)]
  [import-path : String]
  [stdlib-roots : (& svec.Vec)]) : ResultPkgResolve
  (if (compiler-load-pkg-import? (string.copy import-path))
    (compiler-load-resolve-pkg-import-from-disk importer-path import-path)
    (match (compiler-load-resolve-ordinary-file-path
      importer-path
      (string.copy import-path)
      stdlib-roots)
      [(Ok resolved) (Ok resolved)]
      [(Err resolved) (Ok resolved)]
      [(ManifestError diag) (ManifestError diag)])))

(define (compiler-load-session-state-dotted-path-cache-clear-ready!
  [state : (&mut state CompilerLoadSessionState)]
  [index : i64]) : unit
  (unless
    (>= index compiler-load-dotted-path-cache-capacity)
    (set! (array-ref state.dotted-path-cache-ready index) false)
    (set! (array-ref state.dotted-path-cache-values index) "")
    (compiler-load-session-state-dotted-path-cache-clear-ready!
      state
      (+ index 1))))

(define (compiler-load-session-state-dotted-path-arena-ensure!
  [state : (& state CompilerLoadSessionState)]) : i64
  (if (= (array-ref state.dotted-path-cache-owner-arena 0) 0)
    (owned_view.compiler-owned-cell-set!
      state.dotted-path-cache-owner-arena
      0
      (compiler-load-cache-arena-make))
    unit)
  (array-ref state.dotted-path-cache-owner-arena 0))

(define (compiler-load-session-state-dotted-path-cache-reset!
  [state : CompilerLoadSessionState]) : unit
  (compiler-load-session-state-dotted-path-cache-clear-ready! (&mut state) 0)
  (let
    [owner : i64 (array-ref state.dotted-path-cache-owner-arena 0)]
    (set! (array-ref state.dotted-path-cache-owner-arena 0) 0)
    (if (> owner 0)
      (compiler-load-cache-arena-destroy! owner)
      unit))
  (set! (array-ref state.dotted-path-cache-generation 0) (ci.intern-generation)))

(define (compiler-load-dotted-path-cache-reset!) : unit
  (compiler-load-session-state-dotted-path-cache-reset!
    (compiler-load-active-session-state-shared-view)))

(define (compiler-load-session-state-dotted-path-cache-ensure!
  [state : CompilerLoadSessionState]) : unit
  (if (=
    (array-ref state.dotted-path-cache-generation 0)
    (ci.intern-generation))
    unit
    (compiler-load-session-state-dotted-path-cache-reset! state)))

(define (compiler-load-dotted-path-cache-bucket [module-id : i64]) : i64
  (bit-and module-id (- compiler-load-dotted-path-cache-capacity 1)))

(define (compiler-load-session-state-dotted-path-cache-lookup
  [state : (& state CompilerLoadSessionState)]
  [module-id : i64]) : CompilerLoadMaybeString
  (let
    [bucket : i64 (compiler-load-dotted-path-cache-bucket module-id)]
    (if (if (array-ref state.dotted-path-cache-ready bucket)
      (= (array-ref state.dotted-path-cache-keys bucket) module-id)
      false)
      (CompilerLoadSomeString
        (string.copy (array-ref state.dotted-path-cache-values bucket)))
      (CompilerLoadNoString))))

(define (compiler-load-session-state-dotted-path-cache-store!
  [state : (&mut state CompilerLoadSessionState)]
  [module-id : i64]
  [path : String]) : unit
  (let
    [bucket : i64 (compiler-load-dotted-path-cache-bucket module-id)]
    (set! (array-ref state.dotted-path-cache-ready bucket) true)
    (set! (array-ref state.dotted-path-cache-keys bucket) module-id)
    (set! (array-ref state.dotted-path-cache-values bucket) path)))

(define (compiler-load-dotted-module-path-uncached [module-name : (& str)]) : String
  (let
    [n : i64 (string.string-length module-name)]
    [out : String ""]
    (for [i (iterator.range 0 n)]
      (if (string.char-eq (string.string-ref module-name i) '.')
        (set! out (str_cat.str-cat out "/" ""))
        (set! out (str_cat.str-cat out (string.substring module-name i 1) ""))))
    (str_cat.str-cat out ".tl" "")))

(define (compiler-load-session-state-dotted-module-path-id
  [state : CompilerLoadSessionState]
  [module-id : i64]
  [module-name : (& str)]) : String
  (compiler-load-session-state-dotted-path-cache-ensure!
    (owned_view.compiler-owned-shared-view state))
  (match (compiler-load-session-state-dotted-path-cache-lookup state module-id)
    [(CompilerLoadSomeString path) path]
    [(CompilerLoadNoString)
      ;; Cache payloads own a generation independent of caller scratch.
      ;; Both hit and miss paths copy results into the caller's arena before
      ;; a later cache generation can retire this private storage.
      (let
        [retained : String
          (in-arena
            (unsafe
              (arena.from-raw-handle
                (compiler-load-session-state-dotted-path-arena-ensure! state)))
            (let
              [path : String
                (compiler-load-dotted-module-path-uncached module-name)]
              (compiler-load-session-state-dotted-path-cache-store!
                (&mut state)
                module-id
                (string.copy path))
              path))]
        (string.copy retained))]))

(define (compiler-load-dotted-module-path-id
  [module-id : i64]
  [module-name : (& str)]) : String
  (compiler-load-session-state-dotted-module-path-id
    (compiler-load-active-session-state-shared-view)
    module-id
    module-name))

(define (compiler-load-dotted-module-path [module-name : (& str)]) : String
  (compiler-load-dotted-module-path-uncached module-name))

(define (compiler-load-dotted-module-path-from-ast
  [module-name : (& str)]
  [expected-module : ast.AstMaybeModuleName]) : String
  (match expected-module
    [(Some module-id)
      (compiler-load-dotted-module-path-id module-id module-name)]
    [(No) (compiler-load-dotted-module-path-uncached module-name)]))

(define (compiler-load-dotted-module-first-len [module-name : (& str)]) : i64
  (let
    [n : i64 (string.string-length module-name)]
    [i : i64 0]
    [done : bool false]
    (while (and (not done) (< i n))
      (if (string.char-eq (string.string-ref module-name i) '.')
        (set! done true)
        (+= i 1)))
    i))

(define (compiler-load-dotted-module-first [module-name : (& str)]) : String
  (let
    [first-len : i64
      (compiler-load-dotted-module-first-len (& (string.copy module-name)))]
    (string.substring module-name 0 first-len)))

(define (compiler-load-dotted-module-rest
  [module-name : (& str)]
  [first-len : i64]) : String
  (let
    [n : i64 (string.string-length module-name)]
    [rest-start : i64 (+ first-len 1)]
    (if (>= rest-start n)
      ""
      (string.substring module-name rest-start (- n rest-start)))))

(define (compiler-load-dotted-module-last-dot
  [module-name : (& module-name str)]) : i64
  (let
    [index : i64 (- (string.string-length module-name) 1)]
    [found : i64 -1]
    (while (and (< found 0) (>= index 0))
      (if (string.char-eq (string.string-ref module-name index) '.')
        (set! found index)
        (-= index 1)))
    found))

(define (compiler-load-resolved-source-exists-for-tli?
  [tli-addr : i64]
  [path : String]) : bool
  (or
    (compiler-load-tli-addr-contains-path? tli-addr (& path))
    (compiler-load-module-source-on-disk?
      (& compiler-load-active-session-state)
      (& path))
    (compiler-load-embedded-stdlib-contains-path? (& path))))

(define (compiler-load-import-module-id [module-name : (& module-name str)]) : i64
  (compiler-load-parse-context-name-id module-name))

(define (compiler-load-selected-item-id
  [expected-module : ast.AstMaybeModuleName]
  [fallback : (& str)]) : i64
  (match expected-module
    [(Some full-import-id) (ci.intern-dotted-final-id full-import-id)]
    [(No) (compiler-load-import-module-id fallback)]))

(define (compiler-load-resolved-import
  [resolved : String]
  [kind : ast.AstImportKind]
  [module-name : String]
  [alias : ast.AstMaybeImportAlias]) : ResultCompilerLoadResolvedImport
  (let
    [module-id : i64 (compiler-load-import-module-id module-name)]
    (Ok
      (CompilerLoadResolvedImport
        resolved
        kind
        module-name
        (Some module-id)
        alias))))

;; The dotted identity a normalized source PATH has below ROOT, or "" when it
;; lies outside ROOT or a directory or file name holds a dot.
(define (compiler-load-source-identity-below-root
  [path : (& str)]
  [root : (& str)]) : String
  (let
    [prefix : String
      (if (compiler-load-cwd-directory? root)
        ""
        (compiler-load-root-prefix root))]
    [prefix-len : i64 (string.string-length prefix)]
    [path-len : i64 (string.string-length path)]
    [relative : String
      (cond
        [(> prefix-len 0)
          (if (compiler-load-string-prefix-at? path prefix 0)
            (string.substring path prefix-len (- path-len prefix-len))
            "")]
        [(or
            (compiler-load-absolute-path? path)
            (fs.path-normalized-escapes? path))
          ""]
        [else (string.copy path)])]
    (if (compiler-load-tl-path? (& relative))
      (let
        [stem : String
          (compiler-load-strip-tl-extension (string.copy relative))]
        (if (>= (compiler-load-dotted-module-last-dot (& stem)) 0)
          ""
          (compiler-load-module-id-from-path-text (& relative))))
      "")))

;; The identity PATH has below the root of a dependency that the manifest at
;; MANIFEST-PATH names, qualified by its alias as a dependency import spells
;; it; a dependency's own dependencies (DEPTH levels deep) name theirs. ""
;; when no such root holds PATH as a dotted path.
(define (compiler-load-source-identity-below-dependency
  [path : (& str)]
  [manifest-path : (& str)]
  [depth : i64]) : String
  (match (compiler-load-read-manifest manifest-path)
    [(Err _) ""]
    [(Ok manifest)
      (let
        [manifest-dir : String (compiler-load-dirname manifest-path)]
        (for [index
          (iterator.range
            0
            (compiler-pkg-dep-list-count (& manifest.deps.ordered)))]
          (let
            [dep : CompilerPkgDep
              (compiler-pkg-dep-list-at (& manifest.deps.ordered) index)]
            [dep-root : String
              (compiler-load-normalize-path
                (compiler-load-dependency-root
                  (string.copy manifest-dir)
                  (string.copy dep.path)))]
            [nested : String
              (if (> depth 0)
                (compiler-load-source-identity-below-dependency
                  path
                  (&
                    (compiler-load-join-root-path
                      (string.copy dep-root)
                      "typelisp.pkg"))
                  (- depth 1))
                "")]
            [below : String
              (compiler-load-source-identity-below-root path (& dep-root))]
            (cond
              [(> (string.string-length nested) 0) (return nested)]
              [(> (string.string-length below) 0)
                (return (str_cat.str-cat dep.alias "." below))]
              [else unit])))
        "")]))

;; The identity PATH has below a stdlib root, in its absolute or its CLI
;; spelling (`compiler-load-root-source-path`); "" when none holds it.
(define (compiler-load-source-identity-below-stdlib-root
  [path : (& str)]
  [stdlib-roots : (& svec.Vec)]) : String
  (for [i (iterator.range 0 (svec.len stdlib-roots))]
    (let
      [root : String (svec.get stdlib-roots i "")]
      [spelled : String
        (compiler-load-source-identity-below-root
          path
          (&
            (compiler-load-normalize-path
              (&
                (compiler-load-root-source-path
                  (& root)
                  ""
                  (string.copy (& root))
                  (& compiler-load-active-session-state.invocation-paths))))))]
      [below : String
        (if (> (string.string-length spelled) 0)
          spelled
          (compiler-load-source-identity-below-root
            path
            (& (compiler-load-normalize-path (& root)))))]
      (when (> (string.string-length below) 0) (return below))))
  "")

;; The module identity of a moduleless source at normalized PATH: its dotted
;; path below SOURCE-ROOT, the directory of the load's entry, or below a stdlib
;; root; else the alias-qualified path below a dependency root; else its path
;; below the manifest directory, where package imports fall back. Spelled
;; imports never cross a dotted directory below a root, so these names are
;; the spellings that reach the file from its root. "" when no root names it.
(define (compiler-load-source-identity
  [path : (& str)]
  [source-root : (& str)]
  [stdlib-roots : (& svec.Vec)]) : String
  (let
    [below-root : String
      (compiler-load-source-identity-below-root path source-root)]
    (when (> (string.string-length below-root) 0) (return below-root))
    (let
      [below-stdlib-root : String
        (compiler-load-source-identity-below-stdlib-root path stdlib-roots)]
      (when
        (> (string.string-length below-stdlib-root) 0)
        (return below-stdlib-root)))
    (match (compiler-load-discover-manifest
      (&
        (compiler-load-join-root-path (string.copy source-root) "typelisp.pkg")))
      [(CompilerLoadNoPath) ""]
      [(CompilerLoadSomePath manifest-path)
        (let
          [below-dependency : String
            (compiler-load-source-identity-below-dependency
              path
              (& manifest-path)
              8)]
          (if (> (string.string-length below-dependency) 0)
            below-dependency
            (compiler-load-source-identity-below-root
              path
              (& (compiler-load-dirname manifest-path)))))])))

;; A dotted import resolves beside its importer before the load root, so its
;; spelling alone does not name the file: `helper` from `src/nested/user.tl`
;; and from `src/main.tl` are different sources (#11301). A module found
;; beside a nested importer takes its source identity
;; (`compiler-load-source-identity`, here `nested.helper`), whatever module
;; the importer declares; root files keep the spelling, which is that
;; identity. A declared module still overrides this loader identity. An
;; import no root names fails rather than share a spelling.
(define (compiler-load-resolved-import-beside-importer
  [result : ResultCompilerLoadResolvedImport]
  [importer-path : (& str)]
  [source-root : (& str)]
  [stdlib-roots : (& svec.Vec)]) : ResultCompilerLoadResolvedImport
  (match result
    [(Ok import)
      (compiler-load-name-import-beside-importer
        import
        importer-path
        (& (compiler-load-normalize-path source-root))
        stdlib-roots)]
    [(Err message) (Err message)]
    [(ManifestError diag) (ManifestError diag)]))

(define (compiler-load-name-import-beside-importer
  [import : CompilerLoadResolvedImport]
  [importer-path : (& str)]
  [root : (& str)]
  [stdlib-roots : (& svec.Vec)]) : ResultCompilerLoadResolvedImport
  (if (or
    (compiler-load-string-prefix-at? (& import.module-name) "stdlib." 0)
    (match import.kind
      [(or (Module) (ModuleAll) (ModuleItem _)) false]
      [_ true]))
    (Ok import)
    (let
      [importer-dir : String (compiler-load-dirname importer-path)]
      (if (string.eq
        (compiler-load-root-prefix
          (& (compiler-load-normalize-path (& importer-dir))))
        (compiler-load-root-prefix root))
        (Ok import)
        (let
          [module-path : String
            (compiler-load-dotted-module-path-uncached (& import.module-name))]
          (if (not
            (and
              (string.eq
                import.resolved
                (compiler-load-normalize-path
                  (compiler-load-join-root-path
                    importer-dir
                    (string.copy module-path))))
              (not
                (string.eq
                  import.resolved
                  (compiler-load-normalize-path
                    (compiler-load-join-root-path
                      (string.copy root)
                      module-path))))))
            (Ok import)
            (let
              [module-name : String
                (compiler-load-source-identity
                  (& import.resolved)
                  root
                  stdlib-roots)]
              (cond
                [(= (string.string-length module-name) 0)
                  (Err
                    (str_cat.str-cat
                      "compiler-load: import "
                      import.module-name
                      " resolves beside its importer to "
                      import.resolved
                      ", which no source or dependency root names as a dotted path"))]
                [(string.eq module-name import.module-name) (Ok import)]
                [else
                  (Ok
                    (CompilerLoadResolvedImport
                      import.resolved
                      import.kind
                      (string.copy module-name)
                      (Some (compiler-load-import-module-id (& module-name)))
                      import.alias))]))))))))

(define (compiler-load-invalid-selected-import-message
  [import-path : (& str)]
  [module-name : String]) : String
  (str_cat.str-cat
    "compiler-load: import '"
    import-path
    (str_cat.str-cat
      "' leaves more than one segment after loadable module '"
      module-name
      "'; only one selected item is supported")))

;; The directory whose `stdlib/` is the local stdlib tree of a load rooted at
;; IMPORT-ROOT (#2623): the root itself or, for a root inside a `stdlib` tree,
;; the directory holding the innermost such tree, so an entry there reaches its
;; siblings. "" is the cwd.
(define (compiler-load-local-stdlib-tree [import-root : (& str)]) : String
  (let
    [n : i64 (string.string-length import-root)]
    [found : i64 -1]
    (for [i (iterator.range 0 (- n 5))]
      (when
        (and
          (or
            (= i 0)
            (compiler-load-path-separator?
              (string.string-ref import-root (- i 1))))
          (compiler-load-string-prefix-at? import-root "stdlib" i)
          (or
            (= (+ i 6) n)
            (compiler-load-path-separator?
              (string.string-ref import-root (+ i 6)))))
        (set! found i)))
    (if (< found 0)
      (string.copy import-root)
      (string.substring import-root 0 found))))

(define (compiler-load-cwd-directory? [dir : (& str)]) : bool
  (let
    [normalized : String (compiler-load-normalize-path dir)]
    (or (= (string.string-length (& normalized)) 0) (string.eq normalized "."))))

;; Start a load whose entry is rooted at IMPORT-ROOT: its local stdlib tree
;; serves every stdlib resolution until the next entry. The tree lives on the
;; active session, where the resolver reads it, whichever session the entry
;; loads into.
(define (compiler-load-set-local-stdlib-tree! [import-root : (& str)]) : unit
  (compiler-load-session-state-fix-local-stdlib-tree!
    (& compiler-load-active-session-state)
    (compiler-load-local-stdlib-tree import-root)))

;; Make TREE the local stdlib tree of the load. A different tree starts a new
;; load, so the sources settled for the previous one are dropped.
(define (compiler-load-session-state-fix-local-stdlib-tree!
  [state : (& state CompilerLoadSessionState)]
  [tree : String]) : unit
  (let
    [set? : bool
      (=
        (array-length
          (& (array-ref state.embedded-stdlib-provenance.local-tree 0)))
        1)]
    (unless
      (and
        set?
        (string.eq
          (&
            (array-ref
              (array-ref state.embedded-stdlib-provenance.local-tree 0)
              0))
          (& tree)))
      (when
        set?
        (owned_view.compiler-owned-cell-set!
          state.embedded-stdlib-provenance.resolved-embedded
          0
          (compiler-load-no-stdlib-roots))
        (owned_view.compiler-owned-cell-set!
          state.embedded-stdlib-provenance.resolved-disk
          0
          (compiler-load-no-stdlib-roots)))
      (in-arena
        (unsafe
          (arena.from-raw-handle
            (compiler-load-session-state-embedded-provenance-arena state)))
        (let
          [cell : (__tl_dyn-array String) (__tl_make-array String 1)]
          (set! (array-ref cell 0) (string.copy (& tree)))
          (owned_view.compiler-owned-cell-set!
            state.embedded-stdlib-provenance.local-tree
            0
            cell))))))

;; The load's local stdlib tree, or the cwd ("") while no entry or importer
;; has fixed one.
(define (compiler-load-local-stdlib-tree-or-cwd) : CompilerLoadMaybePath
  (CompilerLoadSomePath
    (if (compiler-load-local-stdlib-tree-set?)
      (string.copy
        (&
          (array-ref
            (array-ref
              compiler-load-active-session-state.embedded-stdlib-provenance.local-tree
              0)
            0)))
      "")))

(define (compiler-load-local-stdlib-tree-set?) : bool
  (=
    (array-length
      (&
        (array-ref
          compiler-load-active-session-state.embedded-stdlib-provenance.local-tree
          0)))
    1))

;; The load's local stdlib tree for an importer rooted at IMPORT-ROOT. When no
;; entry set one, the first importer outside any `stdlib` tree fixes it to its
;; own root for the rest of the load, so every route agrees. An importer inside
;; a `stdlib` tree (the prelude, a stdlib-root module, a doc-examples file)
;; belongs to the tree the load chooses and never fixes it.
(define (compiler-load-local-stdlib-tree-or-fix! [import-root : (& str)]) : CompilerLoadMaybePath
  (let
    [tree : String (compiler-load-local-stdlib-tree import-root)]
    (cond
      [(compiler-load-local-stdlib-tree-set?)
        (compiler-load-local-stdlib-tree-or-cwd)]
      [(string.eq (& tree) import-root)
        (compiler-load-session-state-fix-local-stdlib-tree!
          (& compiler-load-active-session-state)
          tree)
        (compiler-load-local-stdlib-tree-or-cwd)]
      [else (CompilerLoadSomePath tree)])))

(define (compiler-load-path-listed?
  [paths : (& (__tl_dyn-array String))]
  [path : (& str)]) : bool
  (any? [index (iterator.range 0 (array-length paths))]
    (string.eq (& (array-ref paths index)) path)))

(define (compiler-load-path-list-with
  [paths : (& (__tl_dyn-array String))]
  [path : (& str)]) : (__tl_dyn-array String)
  (let
    [count : i64 (array-length paths)]
    [grown : (__tl_dyn-array String) (__tl_make-array String (+ count 1))]
    (for [index (iterator.range 0 count)]
      (set! (array-ref grown index) (string.copy (& (array-ref paths index)))))
    (set! (array-ref grown count) (string.copy path))
    grown))

(defenum CompilerLoadResolvedSource
  (ResolvedUnknown)
  (ResolvedEmbedded)
  (ResolvedDisk))

;; The source the resolver settled the `stdlib/...` spelling PATH on in this
;; load, if any.
(define (compiler-load-session-state-resolved-source
  [state : (& state CompilerLoadSessionState)]
  [path : (& str)]) : CompilerLoadResolvedSource
  (let
    [normalized : String (compiler-load-normalize-path path)]
    (cond
      [(compiler-load-path-listed?
          (& (array-ref state.embedded-stdlib-provenance.resolved-embedded 0))
          (& normalized))
        (ResolvedEmbedded)]
      [(compiler-load-path-listed?
          (& (array-ref state.embedded-stdlib-provenance.resolved-disk 0))
          (& normalized))
        (ResolvedDisk)]
      [else (ResolvedUnknown)])))

;; Note that the resolver settled PATH on the embedded stdlib (EMBEDDED?) or on
;; the disk file of that spelling. Only `stdlib/...` spellings are ambiguous.
;; False when this load already settled the spelling on the other source.
(define (compiler-load-session-state-note-resolved-source!
  [state : (& state CompilerLoadSessionState)]
  [path : (& str)]
  [embedded? : bool]) : bool
  (let
    [normalized : String (compiler-load-normalize-path path)]
    [embedded-listed? : bool
      (compiler-load-path-listed?
        (& (array-ref state.embedded-stdlib-provenance.resolved-embedded 0))
        (& normalized))]
    [disk-listed? : bool
      (compiler-load-path-listed?
        (& (array-ref state.embedded-stdlib-provenance.resolved-disk 0))
        (& normalized))]
    (cond
      [(not (compiler-load-stdlib-import? (& normalized))) true]
      [(if embedded?
          disk-listed?
          embedded-listed?)
        false]
      [(if embedded?
          embedded-listed?
          disk-listed?)
        true]
      [else
        (in-arena
          (unsafe
            (arena.from-raw-handle
              (compiler-load-session-state-embedded-provenance-arena state)))
          (if embedded?
            (owned_view.compiler-owned-cell-set!
              state.embedded-stdlib-provenance.resolved-embedded
              0
              (compiler-load-path-list-with
                (&
                  (array-ref
                    state.embedded-stdlib-provenance.resolved-embedded
                    0))
                (& normalized)))
            (owned_view.compiler-owned-cell-set!
              state.embedded-stdlib-provenance.resolved-disk
              0
              (compiler-load-path-list-with
                (& (array-ref state.embedded-stdlib-provenance.resolved-disk 0))
                (& normalized)))))
        true])))

;; Synthetic provenance tags (`<embedded-stdlib>:...`, `<tli-stdlib>:...`,
;; `<generated>`, `tli:...`, empty) never name physical disk files. On Windows,
;; probing `<` / `>` / `:` names via `io.try-file-exists?` returns
;; `ERROR_INVALID_NAME` (`ErrIoBool`) rather than expected absence, which would
;; otherwise make `compiler-load-source-absent?` return `false`.
(define (compiler-load-synthetic-provenance-path? [path : (& str)]) : bool
  (or
    (= (string.string-length path) 0)
    (compiler-load-string-prefix-at? path "<" 0)
    (compiler-load-string-prefix-at? path "tli:" 0)))

;; Whether the loader reads PATH from disk. A spelling the resolver settled on
;; the embedded stdlib never is, whatever file of that name the cwd holds
;; (#10843); one it settled on disk always is. Synthetic provenance tags never
;; name disk files on any host.
(define (compiler-load-module-source-on-disk?
  [state : (& state CompilerLoadSessionState)]
  [path : (& str)]) : bool
  (if (compiler-load-synthetic-provenance-path? path)
    false
    (match (compiler-load-session-state-resolved-source state path)
      [(ResolvedEmbedded) false]
      [(ResolvedDisk) true]
      [(ResolvedUnknown) (not (compiler-load-source-absent? path))])))

(define (compiler-load-resolved-source-conflict-diagnostic
  [path : (& path str)]) : (Box cdiag.CompilerDiagnostic)
  (box
    (cdiag.compiler-diagnostic-load
      SourceRead
      (cdiag.compiler-diagnostic-at-start
        (string.copy path)
        (str_cat.str-cat
          "compiler-load: stdlib module "
          (string.copy path)
          " resolves to both the embedded stdlib and a disk file in this load; pass --stdlib-root to choose one")))))

;; Settle the `stdlib/...` import on PATH, read from the embedded stdlib
;; (EMBEDDED?) or from disk.
(define (compiler-load-settle-stdlib-source [path : String] [embedded? : bool]) : ResultPkgResolve
  (if (compiler-load-session-state-note-resolved-source!
    (& compiler-load-active-session-state)
    (& path)
    embedded?)
    (Ok path)
    (ManifestError (compiler-load-resolved-source-conflict-diagnostic (& path)))))

(define (compiler-load-settle-stdlib-disk-source
  [suffix : String]
  [path : String]) : ResultPkgResolve
  (compiler-load-note-embedded-equivalent-if-matching!
    suffix
    (& (string.copy path)))
  (compiler-load-settle-stdlib-source path false))

;; Resolve the stdlib module MODULE-PATH (`stdlib/<suffix>`). One order serves
;; every importer of a load: the local tree `<LOCAL>/stdlib/` (#2623), the
;; configured and environment roots, the embedded stdlib, and the cwd's
;; `stdlib/` only as a last resort. An implicit prelude module no configured
;; root supplies is the embedded prelude's own copy, so it has no local tree
;; and no cwd fallback; nor does one reached without an importer. A prelude
;; module a root supplies is read from disk anyway, and its importers follow
;; the order above.
(define (compiler-load-resolve-stdlib-module-path
  [importer-path : (& str)]
  [module-path : String]
  [stdlib-roots : (& svec.Vec)]
  [local : CompilerLoadMaybePath]) : ResultPkgResolve
  (match (compiler-load-resolve-stdlib-module-path-probing
    importer-path
    module-path
    stdlib-roots
    local)
    [(Ok resolved) (Ok resolved)]
    [(Err unreadable)
      (ManifestError (compiler-load-source-read-diagnostic (& unreadable)))]
    [(ManifestError diag) (ManifestError diag)]))

;; As above, but a candidate the host cannot probe comes back as `Err` with its
;; path, for a caller that reports it in its own words.
(define (compiler-load-resolve-stdlib-module-path-probing
  [importer-path : (& str)]
  [module-path : String]
  [stdlib-roots : (& svec.Vec)]
  [local : CompilerLoadMaybePath]) : ResultPkgResolve
  (compiler-load-session-state-note-configured-stdlib-roots!
    (& compiler-load-active-session-state)
    stdlib-roots)
  (let
    [suffix : String (compiler-load-stdlib-suffix (string.copy module-path))]
    [prelude? : bool
      (and
        (compiler-load-implicit-prelude-module-path? (& module-path))
        (or
          (= (string.string-length importer-path) 0)
          (match (compiler-load-resolve-stdlib-root (& suffix) stdlib-roots)
            [(RootAbsent) true]
            [_ false])))]
    [cwd-probed? : bool
      (match (& local)
        [(CompilerLoadSomePath dir) (compiler-load-cwd-directory? dir)]
        [(CompilerLoadNoPath) false])]
    [local-candidate : CompilerLoadRootPath
      (match local
        [(CompilerLoadSomePath dir)
          (if prelude?
            (RootAbsent)
            (compiler-load-probe-candidate
              (compiler-load-normalize-path
                (compiler-load-join-root-path dir (string.copy module-path)))))]
        [(CompilerLoadNoPath) (RootAbsent)])]
    (match local-candidate
      [(RootFound local-path)
        (compiler-load-settle-stdlib-disk-source suffix local-path)]
      [(RootProbeFailed local-path) (Err local-path)]
      [(RootAbsent)
        (match (compiler-load-resolve-stdlib-root
          (& (string.copy suffix))
          stdlib-roots)
          [(RootFound root-path)
            (compiler-load-settle-stdlib-disk-source suffix root-path)]
          [(RootProbeFailed root-path) (Err root-path)]
          [(RootAbsent)
            (match (compiler-load-embedded-stdlib-path (string.copy suffix))
              [(CompilerLoadSomePath embedded-path)
                (compiler-load-settle-stdlib-source embedded-path true)]
              [(CompilerLoadNoPath)
                (if (or prelude? cwd-probed?)
                  (Ok module-path)
                  (match (compiler-load-probe-candidate
                    (string.copy module-path))
                    [(RootFound cwd-path)
                      (compiler-load-settle-stdlib-disk-source suffix cwd-path)]
                    [(RootProbeFailed cwd-path) (Err cwd-path)]
                    [(RootAbsent) (Ok module-path)]))])])])))

;; Probe a resolver candidate without aborting: a failed host probe (such as
;; an overlong path or a permission error) is neither a hit nor an absence.
(define (compiler-load-probe-candidate [path : String]) : CompilerLoadRootPath
  (match (io.try-file-exists? (& path))
    [(OkIoBool false) (RootAbsent)]
    [(OkIoBool true) (RootFound path)]
    [(ErrIoBool _) (RootProbeFailed path)]))

;; Settle a local candidate probe, or resolve MODULE-PATH under the stdlib
;; roots with FALLBACK when the candidate is absent.
(define (compiler-load-resolve-candidate-or-root
  [candidate : CompilerLoadRootPath]
  [module-path : (& str)]
  [stdlib-roots : (& svec.Vec)]
  [fallback : String]) : ResultPkgResolve
  (match candidate
    [(RootFound path) (Ok path)]
    [(RootProbeFailed path)
      (ManifestError (compiler-load-source-read-diagnostic (& path)))]
    [(RootAbsent)
      (compiler-load-resolve-root-module-path module-path stdlib-roots fallback)]))

(define (compiler-load-resolve-root-module-path
  [module-path : (& str)]
  [stdlib-roots : (& svec.Vec)]
  [fallback : String]) : ResultPkgResolve
  (match (compiler-load-resolve-stdlib-root-raw module-path stdlib-roots)
    [(RootFound root-path) (Ok root-path)]
    [(RootProbeFailed root-path)
      (ManifestError (compiler-load-source-read-diagnostic (& root-path)))]
    [(RootAbsent) (Ok fallback)]))

(define (compiler-load-nested-import-root? [root : (& root str)]) : bool
  (or
    (compiler-load-string-contains? root "/")
    (compiler-load-string-contains? root "\\")))

(define (compiler-load-resolve-module-path-with-roots
  [importer-path : (& str)]
  [import-root : String]
  [module-path : String]
  [stdlib-roots : (& svec.Vec)]) : ResultPkgResolve
  (if (compiler-load-stdlib-import? module-path)
    (compiler-load-resolve-stdlib-module-path
      importer-path
      module-path
      stdlib-roots
      (compiler-load-local-stdlib-tree-or-fix! (& import-root)))
    (let
      [root-primary : String
        (compiler-load-normalize-path
          (compiler-load-join-root-path
            (string.copy import-root)
            (string.copy module-path)))]
      (if (compiler-load-nested-import-root? import-root)
        (match (compiler-load-probe-candidate (string.copy root-primary))
          [(RootAbsent)
            (let
              [importer-dir : String (compiler-load-dirname importer-path)]
              [importer-primary : String
                (compiler-load-normalize-path
                  (compiler-load-join-root-path
                    (string.copy importer-dir)
                    (string.copy module-path)))]
              (compiler-load-resolve-candidate-or-root
                (if (and
                  (not (string.eq importer-dir import-root))
                  (compiler-load-nested-import-root? importer-dir))
                  (compiler-load-probe-candidate importer-primary)
                  (RootAbsent))
                (& module-path)
                stdlib-roots
                root-primary))]
          [(RootFound path) (Ok path)]
          [(RootProbeFailed path)
            (ManifestError (compiler-load-source-read-diagnostic (& path)))])
        (compiler-load-resolve-root-module-path
          (& module-path)
          stdlib-roots
          root-primary)))))

(define (compiler-load-resolve-module-import-with-roots
  [importer-path : (& str)]
  [import-root : String]
  [module-name : (& str)]
  [stdlib-roots : (& svec.Vec)]) : ResultPkgResolve
  (compiler-load-resolve-module-path-with-roots
    importer-path
    import-root
    (compiler-load-dotted-module-path-uncached module-name)
    stdlib-roots))

(define (compiler-load-resolve-dotted-import-spec-with-roots
  [importer-path : (& str)]
  [import-root : String]
  [import-path : (& str)]
  [expected-module : ast.AstMaybeModuleName]
  [stdlib-roots : (& svec.Vec)]) : ResultPkgResolve
  (let
    [module-path : String
      (compiler-load-dotted-module-path-from-ast
        (& (string.copy import-path))
        expected-module)]
    [first-len : i64
      (compiler-load-dotted-module-first-len (& (string.copy import-path)))]
    [first : String (string.substring (string.copy import-path) 0 first-len)]
    [rest : String
      (compiler-load-dotted-module-rest (& (string.copy import-path)) first-len)]
    (if (or
      (compiler-load-stdlib-import? (string.copy module-path))
      (= (string.string-length rest) 0))
      ;; stdlib or a bare single-segment (local) import: local/roots resolution.
      (compiler-load-resolve-module-path-with-roots
        importer-path
        import-root
        module-path
        stdlib-roots)
      ;; A nested dotted import whose first segment may be a package alias:
      ;; consult the nearest manifest's deps before local/roots resolution so
      ;; dependency sources can import their own dependencies (#2453).
      (match (compiler-load-discover-manifest (& (string.copy importer-path)))
        [(CompilerLoadNoPath)
          (compiler-load-resolve-module-path-with-roots
            importer-path
            import-root
            module-path
            stdlib-roots)]
        [(CompilerLoadSomePath manifest-path)
          (match (compiler-load-read-manifest (& manifest-path))
            [(Err diag) (ManifestError diag)]
            [(Ok manifest)
              (match (compiler-load-pkg-dep-lookup
                (& manifest.deps)
                (string.copy first))
                [(CompilerLoadNoPath)
                  (compiler-load-resolve-module-path-with-roots
                    importer-path
                    import-root
                    module-path
                    stdlib-roots)]
                [(CompilerLoadSomePath dep-path)
                  (if (compiler-load-github-dependency-path?
                    (& (string.copy dep-path)))
                    (Err
                      (str_cat.str-cat
                        "compiler-load: GitHub dependency '"
                        first
                        "' requires fetch support: "
                        import-path))
                    (Ok
                      (compiler-load-normalize-path
                        (compiler-load-join-root-path
                          (compiler-load-dependency-root
                            (compiler-load-dirname manifest-path)
                            dep-path)
                          (compiler-load-dotted-module-path-uncached (& rest))))))])])]))))

;; A package-local module: the importer's directory first (when nested), then
;; the manifest directory, then the stdlib roots.
(define (compiler-load-resolve-package-local-module-path
  [importer-dir : (& str)]
  [primary : String]
  [fallback : String]
  [module-path : (& str)]
  [stdlib-roots : (& svec.Vec)]) : ResultPkgResolve
  (compiler-load-resolve-candidate-or-root
    (match (if (compiler-load-nested-import-root? importer-dir)
      (compiler-load-probe-candidate primary)
      (RootAbsent))
      [(RootAbsent) (compiler-load-probe-candidate (string.copy fallback))]
      [(RootFound path) (RootFound path)]
      [(RootProbeFailed path) (RootProbeFailed path)])
    module-path
    stdlib-roots
    fallback))

(define (compiler-load-resolve-package-module-import
  [module-name : (& str)]
  [expected-module : ast.AstMaybeModuleName]
  [importer-path : (& str)]
  [manifest-dir : String]
  [deps : (& CompilerPkgDeps)]
  [stdlib-roots : (& svec.Vec)]) : ResultPkgResolve
  (let
    [first-len : i64
      (compiler-load-dotted-module-first-len (& (string.copy module-name)))]
    [first : String (string.substring module-name 0 first-len)]
    [module-path : String
      (compiler-load-dotted-module-path-from-ast
        (& (string.copy module-name))
        expected-module)]
    (if (compiler-load-stdlib-import? (string.copy module-path))
      ;; A package load's local tree is the invocation directory, as
      ;; `compiler-load-package-entry-with-runtime-cfg` sets it.
      (compiler-load-resolve-stdlib-module-path
        importer-path
        module-path
        stdlib-roots
        (compiler-load-local-stdlib-tree-or-fix! ""))
      (let
        [rest : String
          (compiler-load-dotted-module-rest
            (& (string.copy module-name))
            first-len)]
        [importer-dir : String (compiler-load-dirname importer-path)]
        [primary : String
          (compiler-load-normalize-path
            (compiler-load-join-root-path
              (string.copy importer-dir)
              (string.copy module-path)))]
        [fallback : String
          (compiler-load-normalize-path
            (compiler-load-join-root-path
              (string.copy manifest-dir)
              (string.copy module-path)))]
        (if (= (string.string-length rest) 0)
          ;; A bare single-segment import names a local module first; the
          ;; package alias only disambiguates nested paths.
          (compiler-load-resolve-package-local-module-path
            (& importer-dir)
            primary
            fallback
            (& module-path)
            stdlib-roots)
          (match (compiler-load-pkg-dep-lookup deps (string.copy first))
            [(CompilerLoadNoPath)
              (compiler-load-resolve-package-local-module-path
                (& importer-dir)
                primary
                fallback
                (& module-path)
                stdlib-roots)]
            [(CompilerLoadSomePath dep-path)
              (if (compiler-load-github-dependency-path?
                (& (string.copy dep-path)))
                (Err
                  (str_cat.str-cat
                    "compiler-load: GitHub dependency '"
                    first
                    "' requires fetch support: "
                    module-name))
                (Ok
                  (compiler-load-normalize-path
                    (compiler-load-join-root-path
                      (compiler-load-dependency-root manifest-dir dep-path)
                      (compiler-load-dotted-module-path-uncached (& rest))))))]))))))

(defenum CompilerLoadImportResolverMode
  (Ordinary String)
  (Package String CompilerPkgDeps))

(defstruct CompilerLoadImportResolver
  (importer-path String)
  (stdlib-roots svec.Vec)
  (mode CompilerLoadImportResolverMode)
  (tli-catalog-addr i64))

(define (compiler-load-ordinary-import-resolver-with-tli
  [importer-path : String]
  [import-root : String]
  [stdlib-roots : svec.Vec]
  [tli-addr : i64]) : CompilerLoadImportResolver
  (CompilerLoadImportResolver
    importer-path
    stdlib-roots
    (Ordinary import-root)
    tli-addr))

(define (compiler-load-ordinary-import-resolver
  [importer-path : String]
  [import-root : String]
  [stdlib-roots : svec.Vec]) : CompilerLoadImportResolver
  (compiler-load-ordinary-import-resolver-with-tli
    importer-path
    import-root
    stdlib-roots
    (array-ref compiler-load-active-session-state.tli-catalog-ptr 0)))

(define (compiler-load-package-import-resolver
  [importer-path : String]
  [manifest-dir : String]
  [deps : CompilerPkgDeps]
  [stdlib-roots : svec.Vec]) : CompilerLoadImportResolver
  (CompilerLoadImportResolver
    importer-path
    stdlib-roots
    (Package manifest-dir deps)
    (array-ref compiler-load-active-session-state.tli-catalog-ptr 0)))

;; Resolve exactly one candidate module while keeping ordinary-root and
;; package/dependency path policy in explicit typed arms. Import grammar and
;; dotted selected-item fallback are shared below this boundary.
(define (compiler-load-resolve-import-candidate
  [resolver : (& CompilerLoadImportResolver)]
  [module-name : (& str)]
  [expected-module : ast.AstMaybeModuleName]) : ResultPkgResolve
  (if (and
    (or
      (compiler-load-string-prefix-at? module-name "stdlib." 0)
      (match (& resolver.mode)
        [(Ordinary _) true]
        [(Package _ _) false]))
    (compiler-load-tli-addr-has-module? resolver.tli-catalog-addr module-name))
    (Ok
      (compiler-load-tli-addr-module-path resolver.tli-catalog-addr module-name))
    (match (owned_view.compiler-owned-reference-shared-view (& resolver.mode))
      [(Ordinary import-root)
        (compiler-load-resolve-dotted-import-spec-with-roots
          (& resolver.importer-path)
          import-root
          module-name
          expected-module
          (& resolver.stdlib-roots))]
      [(Package manifest-dir deps)
        (compiler-load-resolve-package-module-import
          module-name
          expected-module
          (& resolver.importer-path)
          manifest-dir
          (& deps)
          (& resolver.stdlib-roots))])))

(define (compiler-load-search-import-prefix
  [resolver : (& CompilerLoadImportResolver)]
  [original-import-path : (& str)]
  [candidate : String]
  [selected-item : i64]
  [remaining-segments : i64]
  [alias : ast.AstMaybeImportAlias]) : ResultCompilerLoadResolvedImport
  (let
    [candidate-id : i64 (compiler-load-import-module-id candidate)]
    (match (compiler-load-resolve-import-candidate
      resolver
      (& candidate)
      (Some candidate-id))
      [(Ok resolved)
        (if (compiler-load-resolved-source-exists-for-tli?
          resolver.tli-catalog-addr
          (owned_view.compiler-owned-shared-view resolved))
          (if (= remaining-segments 1)
            (compiler-load-resolved-import
              resolved
              (ModuleItem selected-item)
              candidate
              alias)
            (Err
              (compiler-load-invalid-selected-import-message
                original-import-path
                candidate)))
          (let
            [dot : i64 (compiler-load-dotted-module-last-dot candidate)]
            (if (< dot 0)
              (Err "")
              (compiler-load-search-import-prefix
                resolver
                original-import-path
                (string.substring candidate 0 dot)
                selected-item
                (+ remaining-segments 1)
                alias))))]
      [(ManifestError diag) (ManifestError diag)]
      [(Err _)
        (let
          [dot : i64 (compiler-load-dotted-module-last-dot candidate)]
          (if (< dot 0)
            (Err "")
            (compiler-load-search-import-prefix
              resolver
              original-import-path
              (string.substring candidate 0 dot)
              selected-item
              (+ remaining-segments 1)
              alias)))])))

(define (compiler-load-resolve-import-spec-classified
  [resolver : (& CompilerLoadImportResolver)]
  [kind : ast.AstImportKind]
  [import-path : String]
  [expected-module : ast.AstMaybeModuleName]
  [alias : ast.AstMaybeImportAlias]) : ResultCompilerLoadResolvedImport
  (match kind
    [(ModuleAll)
      (let
        [resolved
          (match (compiler-load-resolve-import-candidate
            resolver
            (& import-path)
            expected-module)
            [(Ok resolved) resolved]
            [(Err message) (return (Err message))]
            [(ManifestError diag) (return (ManifestError diag))])]
        (compiler-load-resolved-import resolved ModuleAll import-path alias))]
    [(ModuleItem _)
      (let
        [resolved
          (match (compiler-load-resolve-import-candidate
            resolver
            (& import-path)
            expected-module)
            [(Ok resolved) resolved]
            [(Err message) (return (Err message))]
            [(ManifestError diag) (return (ManifestError diag))])]
        (compiler-load-resolved-import resolved kind import-path alias))]
    [(Module)
      (let
        [original : ResultPkgResolve
          (compiler-load-resolve-import-candidate
            resolver
            (& import-path)
            expected-module)]
        (match original
          [(Ok resolved)
            (if (compiler-load-resolved-source-exists-for-tli?
              resolver.tli-catalog-addr
              (owned_view.compiler-owned-shared-view resolved))
              (compiler-load-resolved-import resolved Module import-path alias)
              (let
                [dot : i64 (compiler-load-dotted-module-last-dot import-path)]
                (if (< dot 0)
                  (compiler-load-resolved-import
                    resolved
                    Module
                    import-path
                    alias)
                  (let
                    [item-text : String
                      (string.substring
                        import-path
                        (+ dot 1)
                        (- (string.string-length import-path) (+ dot 1)))]
                    (match (compiler-load-search-import-prefix
                      resolver
                      (& import-path)
                      (string.substring import-path 0 dot)
                      (compiler-load-selected-item-id
                        expected-module
                        (& item-text))
                      1
                      alias)
                      [(Ok selected) (Ok selected)]
                      [(ManifestError diag) (ManifestError diag)]
                      [(Err message)
                        (if (= (string.string-length message) 0)
                          (compiler-load-resolved-import
                            resolved
                            Module
                            import-path
                            alias)
                          (Err message))])))))]
          [(ManifestError diag) (ManifestError diag)]
          [(Err original-message)
            (let
              [dot : i64 (compiler-load-dotted-module-last-dot import-path)]
              (if (< dot 0)
                (Err original-message)
                (let
                  [item-text : String
                    (string.substring
                      import-path
                      (+ dot 1)
                      (- (string.string-length import-path) (+ dot 1)))]
                  (match (compiler-load-search-import-prefix
                    resolver
                    (& import-path)
                    (string.substring import-path 0 dot)
                    (compiler-load-selected-item-id
                      expected-module
                      (& item-text))
                    1
                    alias)
                    [(Ok selected) (Ok selected)]
                    [(ManifestError diag) (ManifestError diag)]
                    [(Err message)
                      (if (= (string.string-length message) 0)
                        (Err original-message)
                        (Err message))]))))]))]
    [(or (Macro _ _) (MacroDecls _ _))
      (Err
        "compiler-load: module macro imports must be expanded before import resolution")]))

;; Semantic consumers that already know whether an import selects a module or
;; item still need the raw ordinary-root candidate. Keep that API on the same
;; typed resolver boundary without duplicating dotted fallback classification.
(define (compiler-load-resolve-import-spec-with-roots
  [importer-path : String]
  [import-root : String]
  [kind : ast.AstImportKind]
  [import-path : String]
  [expected-module : ast.AstMaybeModuleName]
  [stdlib-roots : (& svec.Vec)]) : ResultPkgResolve
  (if (compiler-load-macro-import-kind? kind)
    (Err
      "compiler-load: module macro imports must be expanded before import resolution")
    (compiler-load-resolve-import-candidate
      (&
        (compiler-load-ordinary-import-resolver
          importer-path
          import-root
          (owned_view.compiler-owned-reference-shared-view stdlib-roots)))
      (& import-path)
      expected-module)))

(define (compiler-load-resolve-package-import-spec
  [importer-path : String]
  [kind : ast.AstImportKind]
  [import-path : String]
  [expected-module : ast.AstMaybeModuleName]
  [stdlib-roots : (& svec.Vec)]
  [manifest-dir : String]
  [deps : (& CompilerPkgDeps)]) : ResultPkgResolve
  (if (compiler-load-macro-import-kind? kind)
    (Err
      "compiler-load: module macro imports must be expanded before import resolution")
    (compiler-load-resolve-import-candidate
      (&
        (compiler-load-package-import-resolver
          importer-path
          manifest-dir
          (owned_view.compiler-owned-reference-shared-view deps)
          (owned_view.compiler-owned-reference-shared-view stdlib-roots)))
      (& import-path)
      expected-module)))

(define (compiler-load-resolve-import-spec-with-tli-and-roots-classified
  [tli-addr : i64]
  [importer-path : String]
  [import-root : String]
  [kind : ast.AstImportKind]
  [import-path : String]
  [expected-module : ast.AstMaybeModuleName]
  [alias : ast.AstMaybeImportAlias]
  [stdlib-roots : (& svec.Vec)]) : ResultCompilerLoadResolvedImport
  (compiler-load-resolve-import-spec-classified
    (&
      (compiler-load-ordinary-import-resolver-with-tli
        importer-path
        import-root
        (owned_view.compiler-owned-reference-shared-view stdlib-roots)
        tli-addr))
    kind
    import-path
    expected-module
    alias))

(define (compiler-load-resolve-import-spec-with-roots-classified
  [importer-path : String]
  [import-root : String]
  [kind : ast.AstImportKind]
  [import-path : String]
  [expected-module : ast.AstMaybeModuleName]
  [alias : ast.AstMaybeImportAlias]
  [stdlib-roots : (& svec.Vec)]) : ResultCompilerLoadResolvedImport
  (compiler-load-resolve-import-spec-with-tli-and-roots-classified
    (array-ref compiler-load-active-session-state.tli-catalog-ptr 0)
    importer-path
    import-root
    kind
    import-path
    expected-module
    alias
    stdlib-roots))

(define (compiler-load-resolve-package-import-spec-classified
  [importer-path : String]
  [kind : ast.AstImportKind]
  [import-path : String]
  [expected-module : ast.AstMaybeModuleName]
  [alias : ast.AstMaybeImportAlias]
  [stdlib-roots : (& svec.Vec)]
  [manifest-dir : String]
  [deps : (& CompilerPkgDeps)]) : ResultCompilerLoadResolvedImport
  (compiler-load-resolve-import-spec-classified
    (&
      (compiler-load-package-import-resolver
        importer-path
        manifest-dir
        (owned_view.compiler-owned-reference-shared-view deps)
        (owned_view.compiler-owned-reference-shared-view stdlib-roots)))
    kind
    import-path
    expected-module
    alias))

(define (compiler-load-package-import-externs?
  [kind : ast.AstImportKind]
  [import-path : (& str)]
  [expected-module : ast.AstMaybeModuleName]
  [deps : (& CompilerPkgDeps)]) : bool
  (match kind
    [(Module)
      (let
        [module-path : String
          (compiler-load-dotted-module-path-from-ast
            (& (string.copy import-path))
            expected-module)]
        [first : String
          (compiler-load-dotted-module-first (& (string.copy import-path)))]
        [rest : String
          (compiler-load-dotted-module-rest
            (& (string.copy import-path))
            (compiler-load-dotted-module-first-len import-path))]
        ;; A bare single-segment import names a local module first; only a
        ;; nested path under a dependency alias is package-extern.
        (if (or
          (compiler-load-stdlib-import? module-path)
          (= (string.string-length rest) 0))
          false
          (match (compiler-load-pkg-dep-lookup deps first)
            [(CompilerLoadSomePath _) true]
            [(CompilerLoadNoPath) false])))]
    [(or (ModuleAll) (ModuleItem _))
      (compiler-load-package-import-externs?
        Module
        import-path
        expected-module
        deps)]
    [(or (Macro _ _) (MacroDecls _ _)) false]))

(define (compiler-load-package-source-expected-module
  [kind : ast.AstImportKind]
  [expected-module : ast.AstMaybeModuleName]
  [package-externs : bool]) : ast.AstMaybeModuleName
  (if package-externs
    (match kind
      ;; A dependency alias selects a package root and source path; it is not
      ;; the dependency source's public module identity. Let an explicit module
      ;; declaration win, while a moduleless source keeps the dotted fallback.
      [(or (Module) (ModuleAll) (ModuleItem _)) No]
      [_ expected-module])
    expected-module))

(define (compiler-load-macro-import-kind? [kind : ast.AstImportKind]) : bool
  (match kind
    [(or (Macro _ _) (MacroDecls _ _)) true]
    [_ false]))

(defenum CompilerLoadIncludeKind
  (RuntimeString)
  (ComptimeString)
  (LzssString)
  (Binary))

(define (compiler-load-include-str-def-with-pools
  [pools : ast.AstNodePoolContext]
  [name : i64]
  [contents : String]) : ast.AstDecl
  (ast.ast-decl-def-id
    name
    (Some (String))
    (ast.ast-node-pool-context-expr-push
      pools
      (Literal (ast.ast-lit-generated-string contents)))))

;; Comptime includes retain their macro declaration and transformer-only bytes.
(define (compiler-load-include-str-comptime-def-with-pools
  [pools : ast.AstNodePoolContext]
  [name : i64]
  [contents : String]) : ast.AstDecl
  (let
    [args : ast.AstExprList (ast.ast-expr-list-with-capacity 1)]
    [literal : i64
      (ast.ast-node-pool-context-expr-push
        pools
        (Literal (ast.ast-lit-generated-string contents)))]
    (ast.ast-expr-list-push (&mut args) literal)
    (ast.ast-decl-def-macro-id
      name
      (ast.ast-macro-param-list-new)
      (String)
      (ast.ast-node-pool-context-expr-push
        pools
        (Call
          (ast.ast-node-pool-context-expr-push
            pools
            (Var (cbi.compiler-builtin-ctfe "expr-string")))
          args)))))

(define (compiler-load-include-bin-def-with-pools
  [pools : ast.AstNodePoolContext]
  [name : i64]
  [contents : String]) : ast.AstDecl
  (ast.ast-decl-def-id
    name
    (Some (ast.ast-ty-dyn-array-with-pools pools (& (U8))))
    (ast.ast-node-pool-context-expr-push pools (BinaryData contents))))

(define (compiler-load-include-str-lzss-def-with-pools
  [pools : ast.AstNodePoolContext]
  [name : i64]
  [contents : (& str)]
  [history : (& str)]) : ast.AstDecl
  (compiler-load-include-bin-def-with-pools
    pools
    name
    (with-scratch (lzss.compiler-lzss-encode history contents))))

(define (compiler-load-include-def-with-pools
  [kind : CompilerLoadIncludeKind]
  [pools : ast.AstNodePoolContext]
  [name : i64]
  [contents : String]
  [importer-path : (& str)]
  [include-path : (& str)]
  [resolved : (& str)]
  [history : (& str)]) : ResultCompilerLoadInclude
  ;; Runtime text includes promise the same UTF-8 contents as source literals.
  ;; Comptime and compressed includes are compiler-owned byte payloads.
  (when
    (match kind
      [(RuntimeString) true]
      [_ false])
    (match (utf8.validate (& contents))
      [(Valid) unit]
      [(Invalid error)
        (return
          (Err
            (box
              (cdiag.compiler-diagnostic-load
                IncludeRead
                (cdiag.compiler-diagnostic-from-source-error
                  (string.copy resolved)
                  (lexer.source-error-at
                    (& contents)
                    error.failure-offset
                    (str_cat.str-cat
                      "compiler-load: invalid UTF-8 include-str "
                      (string.copy include-path)
                      " from "
                      (string.copy importer-path)
                      " at byte "
                      (string.int->string error.failure-offset)
                      " ("
                      (utf8.error-kind-name error.kind)
                      ")")))))))]))
  (Ok
    (match kind
      [(RuntimeString)
        (compiler-load-include-str-def-with-pools pools name contents)]
      [(ComptimeString)
        (compiler-load-include-str-comptime-def-with-pools pools name contents)]
      [(LzssString)
        (compiler-load-include-str-lzss-def-with-pools
          pools
          name
          (& contents)
          history)]
      [(Binary) (compiler-load-include-bin-def-with-pools pools name contents)])))

(define (compiler-load-include-site-diagnostic
  [site : (& ast.AstDeclList)]
  [importer-path : String]
  [message : String])
  (:cold) : cdiag.CompilerDiagnostic
  (match (parser.compiler-parse-decl-origin-span site 0)
    [(Some span)
      (cdiag.compiler-diagnostic-from-ast-span importer-path span message)]
    ;; Virtual include requests have no parsed declaration origin.
    [(None) (cdiag.compiler-diagnostic-at-start importer-path message)]))

(define (compiler-load-include-read-error
  [kind : CompilerLoadIncludeKind]
  [site : (& ast.AstDeclList)]
  [importer-path : String]
  [include-path : String]
  [resolved : String])
  (:cold) : cdiag.CompilerDiagnostic
  (cdiag.compiler-diagnostic-load
    IncludeRead
    (compiler-load-include-site-diagnostic
      site
      (string.copy importer-path)
      (str_cat.str-cat
        "compiler-load: cannot read "
        (match kind
          [(Binary) "include-bin"]
          [_ "include-str"])
        " "
        include-path
        " from "
        importer-path
        " (resolved "
        resolved
        ")"))))

;; The manifest's sibling stdlib inputs also name an embedded suffix when
;; resolved from an absolute path or a cwd below the checkout root.
(define (compiler-load-packed-stdlib-embedded-path
  [include-path : (& str)]
  [resolved : (& str)]) : String
  (let
    [input : String (compiler-load-normalize-path include-path)]
    (if (compiler-load-string-prefix-at? (& input) "../stdlib/" 0)
      (string.substring (& input) 3 (- (string.string-length (& input)) 3))
      (string.copy resolved))))

;; Read canonical bytes for the manifest, including when a successor is
;; built from embedded source. A projection-only seed can still bootstrap,
;; but its bytes must stay a projection-only frame until disk source is used.
(define (compiler-load-include-embedded-contents
  [state : CompilerLoadSessionState]
  [path : (& str)]
  [pack? : bool]) : io.ResultIoString
  (when
    (and pack? (compiler-load-embedded-stdlib-contains-path? path))
    (match (ces.compiler-embedded-stdlib-lookup-view
      (compiler-load-stdlib-suffix path)
      true)
      [(CompilerEmbeddedStdlibSomeSource canonical)
        (let
          [packed : String
            (ces.compiler-embedded-stdlib-source-views (& canonical))]
          (compiler-load-session-state-note-embedded-source!
            (& state)
            path
            (& canonical))
          (return (OkIoString packed)))]
      [(CompilerEmbeddedStdlibNoSource) unit]))
  (match (compiler-load-embedded-stdlib-source-for-path path)
    [(CompilerEmbeddedStdlibSomeSource projection)
      (compiler-load-session-state-note-embedded-source!
        (& state)
        path
        (& projection))
      (OkIoString projection)]
    [(CompilerEmbeddedStdlibNoSource)
      (ErrIoString (IoNotFound (string.copy path)))]))

(defenum ResultCompilerLoadIncludeHistory
  (:must-use)
  (Ok String)
  (Err (Box cdiag.CompilerDiagnostic)))

;; The optional dictionary shares the importer's snapshot. An inventory entry
;; makes its bytes mandatory even after the corresponding file disappears.
(define (compiler-load-include-lzss-history
  [site : (& ast.AstDeclList)]
  [importer-path : (& str)]
  [include-path : (& str)]) : ResultCompilerLoadIncludeHistory
  (unless
    (and
      (compiler-load-tl-path? include-path)
      (compiler-load-tl-path? importer-path))
    (return (Ok "")))
  (let
    [dictionary
      (str_cat.str-cat
        (string.substring
          importer-path
          0
          (- (string.string-length importer-path) 3))
        ".tlsd")]
    [contents : io.ResultIoString
      (match (compiler-load-fetched-source
        (& compiler-load-active-session-state.invocation-paths)
        (& dictionary))
        [(Untracked) (OkIoString "")]
        [(Tracked _)
          (compiler-load-session-try-read-source-text (& dictionary))]
        [(OutsideCheckout)
          ;; An embedded importer has no dictionary beside it on disk.
          (if (or
            (not
              (compiler-load-module-source-on-disk?
                (& compiler-load-active-session-state)
                importer-path))
            (compiler-load-source-absent? (& dictionary)))
            (OkIoString "")
            (compiler-load-session-try-read-source-text (& dictionary)))])]
    (match contents
      [(OkIoString text) (Ok text)]
      [(ErrIoString _)
        (Err
          (box
            (compiler-load-include-read-error
              LzssString
              site
              (string.copy importer-path)
              (string.copy include-path)
              dictionary)))])))

(define (compiler-load-include-resolved-contents
  [state : CompilerLoadSessionState]
  [kind : CompilerLoadIncludeKind]
  [importer-path : (& str)]
  [include-path : (& str)]
  [resolved : (& str)]
  [checkout : i64]) : io.ResultIoString
  (let
    [lzss-source? : bool
      (and
        (compiler-load-tl-path? include-path)
        (match kind
          [(LzssString) true]
          [_ false]))]
    ;; The build selects one resolved manifest for this invocation.
    [pack? : bool
      (and
        lzss-source?
        (not
          (string.eq state.invocation-paths.embedded-stdlib-source-manifest ""))
        (let
          [canonical : String (compiler-load-canonical-path importer-path)]
          (string.eq
            (& state.invocation-paths.embedded-stdlib-source-manifest)
            (& canonical))))]
    [source
      (try
        (if (>= checkout 0)
          (match (compiler-load-fetched-index-member
            (&
              (array-ref
                state.invocation-paths.fetched-sources.indexes.slots
                checkout))
            resolved)
            [(Tracked id)
              (compiler-load-session-state-read-source-with-blob
                (& state)
                resolved
                (& id))]
            [_
              (return
                (compiler-load-include-embedded-contents
                  state
                  include-path
                  pack?))])
          (match (compiler-load-fetched-source
            (& state.invocation-paths)
            resolved)
            [(OutsideCheckout)
              (if (not
                (compiler-load-module-source-on-disk? (& state) resolved))
                (return
                  (compiler-load-include-embedded-contents
                    state
                    (&
                      (if pack?
                        (compiler-load-packed-stdlib-embedded-path
                          include-path
                          resolved)
                        (string.copy resolved)))
                    pack?))
                (compiler-load-session-state-try-read-source-text
                  (& state)
                  resolved))]
            [_
              (compiler-load-session-state-try-read-source-text
                (& state)
                resolved)])))]
    (OkIoString
      (cond
        [pack? (ces.compiler-embedded-stdlib-source-views (& source))]
        [lzss-source? (ces.compiler-embedded-stdlib-payload-source source)]
        [else source]))))

(define (compiler-load-include-from-resolved-with-pools
  [kind : CompilerLoadIncludeKind]
  [site : (& ast.AstDeclList)]
  [importer-path : String]
  [include-path : String]
  [resolved : String]
  [name : i64]
  [pools : ast.AstNodePoolContext]
  [checkout : i64]) : ResultCompilerLoadInclude
  (let
    [state : CompilerLoadSessionState
      (compiler-load-active-session-state-shared-view)]
    (match (compiler-load-include-resolved-contents
      state
      kind
      (& importer-path)
      (& include-path)
      (& resolved)
      checkout)
      [(OkIoString source)
        (let
          [history
            (try
              (match kind
                [(LzssString)
                  (compiler-load-include-lzss-history
                    site
                    (& importer-path)
                    (& include-path))]
                [_ (ResultCompilerLoadIncludeHistory.Ok "")]))]
          (compiler-load-include-def-with-pools
            kind
            pools
            name
            source
            (& importer-path)
            (& include-path)
            (& resolved)
            (& history)))]
      [(ErrIoString _)
        (Err
          (box
            (compiler-load-include-read-error
              kind
              site
              importer-path
              include-path
              resolved)))])))

(define (compiler-load-include-from-resolved
  [kind : CompilerLoadIncludeKind]
  [site : (& ast.AstDeclList)]
  [importer-path : String]
  [include-path : String]
  [resolved : String]
  [name : i64]) : ResultCompilerLoadInclude
  (let
    [pools : ast.AstNodePoolContext (ast.ast-node-pool-context-capture-active)]
    [result : ResultCompilerLoadInclude
      (compiler-load-include-from-resolved-with-pools
        kind
        site
        importer-path
        include-path
        resolved
        name
        pools
        -1)]
    (unsafe
      (ast.ast-node-pool-context-install! pools))
    result))

(define (compiler-load-resolve-ordinary-include
  [kind : CompilerLoadIncludeKind]
  [site : (& ast.AstDeclList)]
  [importer-path : (& str)]
  [include-path : (& str)]
  [stdlib-roots : (& svec.Vec)]) : ResultPkgResolve
  (match (compiler-load-resolve-ordinary-file-path
    importer-path
    (string.copy include-path)
    stdlib-roots)
    [(Ok resolved) (Ok resolved)]
    [(ManifestError diag) (ManifestError diag)]
    [(Err resolved)
      (ManifestError
        (box
          (compiler-load-include-read-error
            kind
            site
            (string.copy importer-path)
            (string.copy include-path)
            resolved)))]))

(define (compiler-load-expand-include-with-pools
  [kind : CompilerLoadIncludeKind]
  [site : (& ast.AstDeclList)]
  [importer-path : String]
  [include-path : String]
  [name : i64]
  [stdlib-roots : (& svec.Vec)]
  [pools : ast.AstNodePoolContext]) : ResultCompilerLoadInclude
  (unless
    (or
      (=
        compiler-load-active-session-state.invocation-paths.fetched-sources.indexes.len
        0)
      (compiler-load-pkg-import? (& include-path)))
    (let
      [canonical
        (source_overlay.compiler-source-canonical-path
          (& compiler-load-active-session-state.invocation-paths.cwd)
          (& importer-path))]
      [index
        (compiler-load-fetched-source-index
          (& compiler-load-active-session-state.invocation-paths)
          (& canonical))]
      (when
        (>= index 0)
        (let
          [resolved
            (source_overlay.compiler-source-canonical-path
              (& compiler-load-active-session-state.invocation-paths.cwd)
              (&
                (compiler-load-join-import-path
                  (& canonical)
                  (string.copy (& include-path)))))]
          (unless
            (source_overlay.compiler-source-path-under?
              (&
                (array-ref
                  compiler-load-active-session-state.invocation-paths.fetched-sources.indexes.slots
                  index).root)
              (& resolved))
            (return
              (Err
                (box
                  (compiler-load-include-read-error
                    kind
                    site
                    importer-path
                    include-path
                    resolved)))))
          (return
            (compiler-load-include-from-resolved-with-pools
              kind
              site
              importer-path
              include-path
              resolved
              name
              pools
              index))))))
  (match (if (compiler-load-pkg-import? include-path)
    (compiler-load-resolve-pkg-import-from-disk
      (& importer-path)
      (string.copy include-path))
    (compiler-load-resolve-ordinary-include
      kind
      site
      (& importer-path)
      (& include-path)
      stdlib-roots))
    [(Ok resolved)
      (compiler-load-include-from-resolved-with-pools
        kind
        site
        importer-path
        include-path
        resolved
        name
        pools
        -1)]
    [(ManifestError diag) (Err diag)]
    [(Err message)
      (Err
        (box
          (cdiag.compiler-diagnostic-load
            ImportResolution
            (compiler-load-include-site-diagnostic site importer-path message))))]))

(define (compiler-load-decl-list-prepend-with-origin
  [head : (& ast.AstDecl)]
  [origin : parser.CompilerParseMaybeDeclSpan]
  [rest : ast.AstDeclList]) : ast.AstDeclList
  (let
    [rest-key : i64 (parser.compiler-parse-decl-list-storage-key (& rest))]
    [out : ast.AstDeclList
      (ast.ast-decl-list-prepend-builder
        (owned_view.compiler-owned-reference-shared-view head)
        (ast.ast-place-shared-view rest))]
    [same-storage : bool
      (= rest-key (parser.compiler-parse-decl-list-storage-key (& out)))]
    (if same-storage
      (begin
        (parser.compiler-parse-decl-origin-register-maybe! (& out) 0 origin)
        out)
      (begin
        (parser.compiler-parse-decl-origin-register-maybe! (& out) 0 origin)
        (parser.compiler-parse-decl-origin-register-list-aliases!
          (& out)
          1
          (& rest))
        out))))

;; Include expansion precedes the recursive tail load. Only its successful
;; result reaches this shared declaration/path/module publication boundary.
(define (compiler-load-prepend-include
  [kind : CompilerLoadIncludeKind]
  [expanded : (& ast.AstDecl)]
  [source : (& ast.AstDeclList)]
  [importer-path : String]
  [owner-id : i64]
  [provenance-id : i64]
  [module-id : i64]
  [rest : ResultCompilerLoadWithPaths]) : ResultCompilerLoadWithPaths
  (match rest
    [(Ok decls paths modules seen)
      (Ok
        (match kind
          ;; Preserve the existing LZSS declaration-origin policy.
          [(LzssString)
            (ast.ast-decl-list-prepend-builder
              (owned_view.compiler-owned-reference-shared-view expanded)
              decls)]
          [_
            (compiler-load-decl-list-prepend-from-source expanded source decls)])
        (ast.ast-decl-path-list-prepend-builder-with-owner-and-provenance-id
          importer-path
          owner-id
          provenance-id
          paths)
        (ast.ast-decl-module-list-prepend-builder-id module-id modules)
        seen)]
    [(Err diagnostic) (Err diagnostic)]))

(define (compiler-load-decl-list-prepend-from-source
  [head : (& ast.AstDecl)]
  [source : (& ast.AstDeclList)]
  [rest : ast.AstDeclList]) : ast.AstDeclList
  (let
    [rest-key : i64 (parser.compiler-parse-decl-list-storage-key (& rest))]
    [out : ast.AstDeclList
      (ast.ast-decl-list-prepend-builder
        (owned_view.compiler-owned-reference-shared-view head)
        (ast.ast-place-shared-view rest))]
    [same-storage : bool
      (= rest-key (parser.compiler-parse-decl-list-storage-key (& out)))]
    ;; Normal source aliases are cheap and may carry a semantic sidecar even
    ;; when their declaration kind has no declaration-span record. Recording
    ;; the alias unconditionally avoids scanning every prior semantic run for
    ;; each declaration flattened by the loader.
    (parser.compiler-parse-decl-origin-register-alias-record!
      (& out)
      0
      1
      (parser.compiler-parse-decl-list-storage-key source)
      source.offset
      false)
    (if same-storage
      unit
      (parser.compiler-parse-decl-origin-register-list-aliases!
        (& out)
        1
        (& rest)))
    out))

(define (compiler-load-decl-list-prepend
  [head : (& ast.AstDecl)]
  [rest : ast.AstDeclList]) : ast.AstDeclList
  (compiler-load-decl-list-prepend-with-origin head (None) rest))

(define (compiler-load-decl-list-append
  [left : (& ast.AstDeclList)]
  [right : (& ast.AstDeclList)]) : ast.AstDeclList
  (let
    [out : ast.AstDeclList
      (ast.ast-decl-list-with-capacity
        (+ (ast.ast-decl-list-len left) (ast.ast-decl-list-len right)))]
    (ast.ast-decl-list-append-from (&mut out) left 0)
    (ast.ast-decl-list-append-from (&mut out) right 0)
    (parser.compiler-parse-decl-origin-register-list-aliases! (& out) 0 left)
    (parser.compiler-parse-decl-origin-register-list-aliases!
      (& out)
      (ast.ast-decl-list-len left)
      right)
    out))

(define (compiler-load-decl-list-append-onto
  [left : (& ast.AstDeclList)]
  [right : (& ast.AstDeclList)]) : ast.AstDeclList
  (let
    [left-len : i64 (ast.ast-decl-list-len left)]
    [right-len : i64 (ast.ast-decl-list-len right)]
    [right-key : i64 (parser.compiler-parse-decl-list-storage-key right)]
    [right-slots : (__tl_dyn-array ast.AstDecl)
      (owned_view.compiler-owned-reference-shared-view (& right.slots))]
    [out : ast.AstDeclList
      (if (and
        (<= left-len right.offset)
        right.prependable
        (not
          (unsafe
            (=
              (ptr->int (ptr-cast (__tl_array-data left.slots) : (Ptr u8)))
              (ptr->int (ptr-cast (__tl_array-data right.slots) : (Ptr u8)))))))
        (let
          [new-offset : i64 (- right.offset left-len)]
          (ast.ast-decl-list-copy-to
            (&mut right-slots)
            (& left.slots)
            left.offset
            new-offset
            0
            left-len)
          (ast.AstDeclList right-slots new-offset (+ left-len right-len) true))
        (let
          [out : ast.AstDeclList
            (ast.ast-decl-list-with-capacity (+ left-len right-len))]
          (ast.ast-decl-list-append-from (&mut out) left 0)
          (ast.ast-decl-list-append-from (&mut out) right 0)
          out))]
    [same-storage : bool
      (= right-key (parser.compiler-parse-decl-list-storage-key (& out)))]
    (parser.compiler-parse-decl-origin-register-list-aliases! (& out) 0 left)
    (if same-storage
      unit
      (parser.compiler-parse-decl-origin-register-list-aliases!
        (& out)
        left-len
        right))
    out))

(define (compiler-load-decl-path-list-append
  [left : (& ast.AstDeclPathList)]
  [right : (& ast.AstDeclPathList)]) : ast.AstDeclPathList
  (let
    [out : ast.AstDeclPathList
      (ast.ast-decl-path-list-with-capacity
        (+ (ast.ast-decl-path-list-len left) (ast.ast-decl-path-list-len right)))]
    (ast.ast-decl-path-list-append-from (&mut out) left 0)
    (ast.ast-decl-path-list-append-from (&mut out) right 0)
    out))

(define (compiler-load-decl-path-list-append-onto
  [left : (& ast.AstDeclPathList)]
  [right : ast.AstDeclPathList]) : ast.AstDeclPathList
  (let
    [left-len : i64 (ast.ast-decl-path-list-len left)]
    [right-len : i64 (ast.ast-decl-path-list-len (& right))]
    [right-slots : (__tl_dyn-array String)
      (ast.ast-place-shared-view right.slots)]
    [right-owner-ids : (__tl_dyn-array i64)
      (ast.ast-place-shared-view right.owner-ids)]
    [left-capacity : i64 (array-length left.slots)]
    [right-capacity : i64 (array-length right.slots)]
    (if (and
      (<= left-len right.offset)
      right.prependable
      (not
        (unsafe
          (=
            (ptr->int (ptr-cast (__tl_array-data left.slots) : (Ptr u8)))
            (ptr->int (ptr-cast (__tl_array-data right.slots) : (Ptr u8)))))))
      (let
        [new-offset : i64 (- right.offset left-len)]
        (ast.ast-decl-path-list-copy-to
          (&mut right-slots)
          (& left.slots)
          left.offset
          new-offset
          0
          left-len)
        (ast.ast-decl-module-list-copy-to
          (&mut right-owner-ids)
          (& left.owner-ids)
          left.offset
          new-offset
          0
          left-len)
        (ast.ast-decl-module-list-copy-to
          (&mut right-owner-ids)
          (& left.owner-ids)
          (+ left-capacity left.offset)
          (+ right-capacity new-offset)
          0
          left-len)
        (ast.AstDeclPathList
          right-slots
          right-owner-ids
          new-offset
          (+ left-len right-len)
          true))
      (let
        [out : ast.AstDeclPathList
          (ast.ast-decl-path-list-with-capacity (+ left-len right-len))]
        (ast.ast-decl-path-list-append-from (&mut out) left 0)
        (ast.ast-decl-path-list-append-from (&mut out) (& right) 0)
        out))))

(define (compiler-load-decl-module-list-append
  [left : (& ast.AstDeclModuleList)]
  [right : (& ast.AstDeclModuleList)]) : ast.AstDeclModuleList
  (let
    [out : ast.AstDeclModuleList
      (ast.ast-decl-module-list-with-capacity
        (+
          (ast.ast-decl-module-list-len left)
          (ast.ast-decl-module-list-len right)))]
    (ast.ast-decl-module-list-append-from (&mut out) left 0)
    (ast.ast-decl-module-list-append-from (&mut out) right 0)
    out))

(define (compiler-load-decl-module-list-append-onto
  [left : (& ast.AstDeclModuleList)]
  [right : (& ast.AstDeclModuleList)]) : ast.AstDeclModuleList
  (let
    [left-len : i64 (ast.ast-decl-module-list-len left)]
    [right-len : i64 (ast.ast-decl-module-list-len right)]
    [right-slots : (__tl_dyn-array i64)
      (owned_view.compiler-owned-reference-shared-view (& right.slots))]
    (if (and
      (<= left-len right.offset)
      right.prependable
      (not
        (unsafe
          (=
            (ptr->int (ptr-cast (__tl_array-data left.slots) : (Ptr u8)))
            (ptr->int (ptr-cast (__tl_array-data right.slots) : (Ptr u8)))))))
      (let
        [new-offset : i64 (- right.offset left-len)]
        (ast.ast-decl-module-list-copy-to
          (&mut right-slots)
          (& left.slots)
          left.offset
          new-offset
          0
          left-len)
        (ast.AstDeclModuleList
          right-slots
          new-offset
          (+ left-len right-len)
          true))
      (let
        [out : ast.AstDeclModuleList
          (ast.ast-decl-module-list-with-capacity (+ left-len right-len))]
        (ast.ast-decl-module-list-append-from (&mut out) left 0)
        (ast.ast-decl-module-list-append-from (&mut out) right 0)
        out))))

(define compiler-load-core-macro-prelude-path : String
  "stdlib/core_macros.tl")
(define compiler-load-clone-prelude-path : String
  "stdlib/clone.tl")
(define compiler-load-runtime-prelude-path : String
  "stdlib/runtime.tl")

(define (compiler-load-runtime-prelude-path-shared-view) : String
  (compiler-load-global-shared-view compiler-load-runtime-prelude-path))

;; The stdlib modules every implicit prelude load reads: the runtime and core
;; macro roots, plus what core_macros imports (clone, comptime).
(define compiler-load-comptime-prelude-path : String
  "stdlib/comptime.tl")

(define (compiler-load-implicit-prelude-module-path? [path : (& path str)]) : bool
  (let
    [normalized : String (compiler-load-normalize-path path)]
    (or
      (string.eq normalized compiler-load-runtime-prelude-path)
      (string.eq normalized compiler-load-core-macro-prelude-path)
      (string.eq normalized compiler-load-clone-prelude-path)
      (string.eq normalized compiler-load-comptime-prelude-path))))

;; A rootless prelude reads its modules from the embedded stdlib, whose inline
;; tests are blanked (#8713), and a named source with the same canonical path
;; is then deduplicated against that copy (#8813). For such a source that no
;; configured root resolves, add the source's own stdlib root so the prelude
;; reads the named file. Other paths keep `roots` unchanged.
(define (compiler-load-roots-with-implicit-prelude-source
  [path : (& path str)]
  [roots : svec.Vec]) : svec.Vec
  (let
    [normalized : String (compiler-load-normalize-path path)]
    (if (and
      (compiler-load-implicit-prelude-module-path? (& normalized))
      (io.file-exists? (string.copy path))
      (match (compiler-load-resolve-stdlib-root
        (& (compiler-load-stdlib-suffix (& normalized)))
        (& roots))
        [(RootAbsent) true]
        [_ false]))
      ;; Copy first: callers share one `roots` across sources, and pushing
      ;; would publish this source's root (and its arena) to the next one.
      (compiler-load-string-vec-push-copy
        (svec.clone-vec (& roots))
        (string.substring (& normalized) 0 7))
      roots)))

;; Replace declarations' provenance-id matching FROM-PROVENANCE-ID or
;; ALT-FROM-PROVENANCE-ID with TO-PROVENANCE-ID while preserving their logical
;; display path and owner-id. Declarations from transitively imported modules
;; keep their own provenance.
(define (compiler-load-stamp-paths-provenance-ids
  [paths : ast.AstDeclPathList]
  [from-provenance-id : i64]
  [alt-from-provenance-id : i64]
  [to-provenance-id : i64]) : ast.AstDeclPathList
  (if (and
    (= from-provenance-id to-provenance-id)
    (= alt-from-provenance-id to-provenance-id))
    paths
    (let
      [count : i64 (ast.ast-decl-path-list-len (& paths))]
      [out : ast.AstDeclPathList (ast.ast-decl-path-list-with-capacity count)]
      (for [index (iterator.range 0 count)]
        (let
          [prov-id : i64
            (ast.ast-decl-path-list-provenance-id
              (& paths)
              index
              cbi.compiler-builtin-id-fix-empty)]
          (ast.ast-decl-path-list-push-with-owner-and-provenance-id
            (&mut out)
            (ast.ast-decl-path-list-get (& paths) index "")
            (ast.ast-decl-path-list-owner-id
              (& paths)
              index
              cbi.compiler-builtin-id-fix-empty)
            (if (or
              (= prov-id from-provenance-id)
              (= prov-id alt-from-provenance-id))
              to-provenance-id
              prov-id))))
      out)))

(define (compiler-load-stamp-paths-provenance
  [paths : ast.AstDeclPathList]
  [from-provenance-id : i64]
  [to-provenance-id : i64]) : ast.AstDeclPathList
  (compiler-load-stamp-paths-provenance-ids
    paths
    from-provenance-id
    from-provenance-id
    to-provenance-id))

(define (compiler-load-stamp-seen-provenance-ids
  [seen : sym_i64_env.SymI64Env]
  [from-provenance-id : i64]
  [alt-from-provenance-id : i64]
  [to-provenance-id : i64]) : sym_i64_env.SymI64Env
  (if (and
    (= from-provenance-id to-provenance-id)
    (= alt-from-provenance-id to-provenance-id))
    seen
    (let
      [out : sym_i64_env.SymI64Env seen]
      [cursor : sym_i64_env.SymI64Env seen]
      [done : bool false]
      (while (not done)
        (match (sym_i64_env.sym-i64-view cursor)
          [(SymI64ViewNil) (set! done true)]
          [(SymI64ViewBind key holder rest)
            (when
              (and
                (> holder 1)
                (or
                  (= holder from-provenance-id)
                  (= holder alt-from-provenance-id)))
              (let
                [current : i64
                  (sym_i64_env.sym-i64-lookup-id-or (& out) key -1)]
                (when
                  (or
                    (= current from-provenance-id)
                    (= current alt-from-provenance-id))
                  (set!
                    out
                    (sym_i64_env.sym-i64-bind-id out key to-provenance-id)))))
            (set! cursor rest)]))
      out)))

(define (compiler-load-stamp-result-provenance-id
  [result : ResultCompilerLoadWithPaths]
  [from-id : i64]
  [from-path : (& str)]
  [to-path : (& str)]) : ResultCompilerLoadWithPaths
  (match result
    [(Ok decls paths modules seen)
      (let
        [alt-from-id : i64 (compiler-load-source-path-id from-path)]
        [to-id : i64 (compiler-load-source-path-id to-path)]
        (Ok
          decls
          (compiler-load-stamp-paths-provenance-ids
            paths
            from-id
            alt-from-id
            to-id)
          modules
          (compiler-load-stamp-seen-provenance-ids
            seen
            from-id
            alt-from-id
            to-id)))]
    [(Err diag) (Err diag)]))

(define (compiler-load-stamp-result-provenance
  [result : ResultCompilerLoadWithPaths]
  [from-path : (& str)]
  [to-path : (& str)]) : ResultCompilerLoadWithPaths
  (compiler-load-stamp-result-provenance-id
    result
    (compiler-load-source-path-id from-path)
    from-path
    to-path))

;; Prelude source selection is physical, but its loader path is deliberately
;; canonical. That keeps module identity, import restoration, diagnostics, and
;; deduplication independent of the absolute/relative spelling of a stdlib root.
(define (compiler-load-stdlib-prelude-file-with-roots-cfg
  [path : (& str)]
  [seen : sym_i64_env.SymI64Env]
  [stdlib-roots : (& svec.Vec)]
  [cfgs : sym_i64_env.SymI64Env]) : ResultCompilerLoadWithPaths
  (compiler-load-session-state-note-configured-stdlib-roots!
    (& (compiler-load-serial-test-session-state))
    stdlib-roots)
  (when
    (compiler-load-tli-active?)
    (let
      [mod-name : String (compiler-load-canonical-module-id-from-path path)]
      (when
        (compiler-load-tli-has-module? (& mod-name))
        (return
          (compiler-load-session-state-tli-hydrate-module!
            (& (compiler-load-serial-test-session-state))
            (& mod-name)
            seen
            stdlib-roots
            cfgs
            (ast.ast-node-pool-context-capture-active))))))
  (let
    [suffix : String (compiler-load-stdlib-suffix (string.copy path))]
    (match (compiler-load-resolve-stdlib-root
      (& (string.copy suffix))
      stdlib-roots)
      [(RootFound source-path)
        (compiler-load-note-embedded-equivalent-if-matching!
          suffix
          (& (string.copy source-path)))
        (compiler-load-note-prelude-load-result
          path
          (compiler-load-stamp-result-provenance
            (compiler-load-source-with-paths-and-roots-cfg
              (& (string.copy path))
              (&
                (match (compiler-load-session-try-read-source-text
                  (& source-path))
                  [(OkIoString text) text]
                  [(ErrIoString _)
                    (return
                      (Err
                        (compiler-load-source-read-diagnostic (& source-path))))]))
              seen
              stdlib-roots
              cfgs)
            path
            (& source-path)))]
      [(RootProbeFailed source-path)
        (Err (compiler-load-source-read-diagnostic (& source-path)))]
      [(RootAbsent)
        (match (compiler-load-embedded-stdlib-source suffix)
          [(CompilerEmbeddedStdlibSomeSource source)
            (compiler-load-note-embedded-module! (& (string.copy path)))
            (compiler-load-session-note-embedded-stdlib-source!)
            (compiler-load-stamp-result-provenance
              (compiler-load-source-with-paths-and-roots-cfg
                (& (string.copy path))
                (& source)
                seen
                stdlib-roots
                cfgs)
              path
              (& (compiler-load-embedded-stdlib-provenance-path path)))]
          [(CompilerEmbeddedStdlibNoSource)
            (cfg
              test
              (compiler-load-session-state-note-stdlib-root!
                (& compiler-load-active-session-state)
                "stdlib"))
            (compiler-load-file-with-paths-and-roots-cfg
              path
              seen
              stdlib-roots
              cfgs)])])))

(define (compiler-load-stdlib-prelude-source-with-roots-cfg-with-pools
  [load-state : CompilerLoadSessionState]
  [path : (& str)]
  [source : (& str)]
  [seen : sym_i64_env.SymI64Env]
  [stdlib-roots : (& svec.Vec)]
  [cfgs : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]) : ResultCompilerLoadWithPaths
  (compiler-load-source-with-paths-and-roots-expect-cfg-with-pools
    load-state
    path
    source
    seen
    stdlib-roots
    No
    cfgs
    pools))

(define (compiler-load-stdlib-prelude-file-with-roots-cfg-with-pools
  [load-state : CompilerLoadSessionState]
  [path : (& str)]
  [seen : sym_i64_env.SymI64Env]
  [stdlib-roots : (& svec.Vec)]
  [cfgs : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]) : ResultCompilerLoadWithPaths
  (compiler-load-session-state-note-configured-stdlib-roots!
    (& load-state)
    stdlib-roots)
  (compiler-load-session-state-note-configured-stdlib-roots!
    (& (compiler-load-serial-test-session-state))
    stdlib-roots)
  (when
    (compiler-load-session-state-tli-active? (& load-state))
    (let
      [mod-name : String (compiler-load-canonical-module-id-from-path path)]
      (when
        (compiler-load-session-state-tli-has-module?
          (& load-state)
          (& mod-name))
        (return
          (compiler-load-session-state-tli-hydrate-module!
            (& load-state)
            (& mod-name)
            seen
            stdlib-roots
            cfgs
            pools)))))
  (let
    [suffix : String (compiler-load-stdlib-suffix (string.copy path))]
    (match (compiler-load-resolve-stdlib-root
      (& (string.copy suffix))
      stdlib-roots)
      [(RootFound source-path)
        (compiler-load-session-state-note-embedded-equivalent-if-matching!
          (& load-state)
          suffix
          (& (string.copy source-path)))
        (let
          [text : String
            (match (compiler-load-session-state-try-read-source-text
              (& load-state)
              (& source-path))
              [(OkIoString value) value]
              [(ErrIoString _)
                (return
                  (Err (compiler-load-source-read-diagnostic (& source-path))))])]
          (compiler-load-note-prelude-load-result
            path
            (compiler-load-stamp-result-provenance
              (compiler-load-stdlib-prelude-source-with-roots-cfg-with-pools
                load-state
                (& (string.copy path))
                (& text)
                seen
                stdlib-roots
                cfgs
                pools)
              path
              (& source-path))))]
      [(RootProbeFailed source-path)
        (Err (compiler-load-source-read-diagnostic (& source-path)))]
      [(RootAbsent)
        (match (compiler-load-embedded-stdlib-source suffix)
          [(CompilerEmbeddedStdlibSomeSource source)
            (compiler-load-session-state-note-stdlib-origin!
              load-state
              (& (string.copy path))
              true)
            (compiler-load-session-state-note-embedded-stdlib-source!
              (& load-state))
            (compiler-load-stamp-result-provenance
              (compiler-load-stdlib-prelude-source-with-roots-cfg-with-pools
                load-state
                path
                (& source)
                seen
                stdlib-roots
                cfgs
                pools)
              path
              (& (compiler-load-embedded-stdlib-provenance-path path)))]
          [(CompilerEmbeddedStdlibNoSource)
            (cfg
              test
              (compiler-load-session-state-note-stdlib-root!
                (& load-state)
                "stdlib"))
            (compiler-load-file-with-paths-and-roots-cfg-with-pools
              load-state
              path
              seen
              stdlib-roots
              cfgs
              pools)])])))

;; `stdlib/core_macros.tl` infers as `stdlib.core_macros`. Add a root module
;; marker after loading it so the following entry resumes in the root module,
;; matching import restoration and keeping module-less `main` discoverable.
(define (compiler-load-append-root-module-marker
  [loaded : ResultCompilerLoadWithPaths]) : ResultCompilerLoadWithPaths
  (match loaded
    [(Ok decls paths modules seen)
      (Ok
        (compiler-load-decl-list-append
          (& decls)
          (&
            (ast.ast-decl-cons
              (& (ast.ast-decl-module-id cbi.compiler-builtin-id-fix-empty))
              (& (ast.ast-decl-list-new)))))
        (compiler-load-decl-path-list-append
          (& paths)
          (&
            (ast.ast-decl-path-list-prepend-builder-with-owner-and-provenance-id
              (string.copy (& compiler-load-core-macro-prelude-path))
              (ast.ast-decl-path-list-owner-id
                (& paths)
                0
                cbi.compiler-builtin-id-fix-empty)
              (ast.ast-decl-path-list-provenance-id
                (& paths)
                0
                cbi.compiler-builtin-id-fix-empty)
              (ast.ast-decl-path-list-new))))
        (compiler-load-decl-module-list-append
          (& modules)
          (&
            (ast.ast-decl-module-cons-id
              cbi.compiler-builtin-id-fix-empty
              (& (ast.ast-decl-module-list-new)))))
        seen)]
    [(Err diag) (Err diag)]))

(define (compiler-load-core-macro-prelude-with-roots-cfg
  [seen : sym_i64_env.SymI64Env]
  [stdlib-roots : (& svec.Vec)]
  [cfgs : sym_i64_env.SymI64Env]) : ResultCompilerLoadWithPaths
  (compiler-load-append-root-module-marker
    (compiler-load-stdlib-prelude-file-with-roots-cfg
      (& (string.copy (& compiler-load-core-macro-prelude-path)))
      seen
      stdlib-roots
      cfgs)))

(define (compiler-load-core-macro-prelude-with-roots-cfg-with-pools
  [load-state : CompilerLoadSessionState]
  [seen : sym_i64_env.SymI64Env]
  [stdlib-roots : (& svec.Vec)]
  [cfgs : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]) : ResultCompilerLoadWithPaths
  (compiler-load-append-root-module-marker
    (compiler-load-stdlib-prelude-file-with-roots-cfg-with-pools
      load-state
      (& (string.copy (& compiler-load-core-macro-prelude-path)))
      seen
      stdlib-roots
      cfgs
      pools)))

;; The executable prefix is one ordered runtime/macro load. Driver and
;; in-memory source jobs must use the same paths, cfgs and module columns.
(define (compiler-load-executable-prelude
  [load-state : CompilerLoadSessionState]
  [stdlib-roots : svec.Vec]
  [cfgs : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]) : ResultCompilerLoadWithPaths
  (match (compiler-load-stdlib-prelude-file-with-roots-cfg-with-pools
    (owned_view.compiler-owned-shared-view load-state)
    (& compiler-load-runtime-prelude-path)
    (sym_i64_env.sym-i64-empty)
    (& stdlib-roots)
    cfgs
    pools)
    [(Ok runtime-decls runtime-paths runtime-modules runtime-seen)
      (match (compiler-load-core-macro-prelude-with-roots-cfg-with-pools
        load-state
        runtime-seen
        (& stdlib-roots)
        cfgs
        pools)
        [(Ok macro-decls macro-paths macro-modules macro-seen)
          (Ok
            (compiler-load-decl-list-append (& runtime-decls) (& macro-decls))
            (compiler-load-decl-path-list-append
              (& runtime-paths)
              (& macro-paths))
            (compiler-load-decl-module-list-append
              (& runtime-modules)
              (& macro-modules))
            macro-seen)]
        [(Err diag) (Err diag)])]
    [(Err diag) (Err diag)]))

(define (compiler-load-drop-paths [result : ResultCompilerLoadWithPaths]) : ResultCompilerLoad
  (match result
    [(Ok decls _ _ seen) (Ok decls seen)]
    [(Err diag) (Err diag)]))

(define (compiler-load-parse-context-name-id [name : (& name str)]) : i64
  (ci.intern-source-slice name 0 (ci.intern-private-string-length name)))

(define (compiler-load-source-path-id [path : (& path str)]) : i64
  (ci.intern-source-slice path 0 (ci.intern-private-string-length path)))

(define (compiler-load-seen-module-contains?
  [seen : sym_i64_env.SymI64Env]
  [_name : (& str)]
  [name-id : i64]) : bool
  (sym_i64_env.sym-i64-contains-id seen name-id))

;; A module's value in `seen` is the source that holds it. A surface's own
;; `seen` set is serialized without holders, as 1.
(define (compiler-load-seen-module-bind
  [seen : sym_i64_env.SymI64Env]
  [_name : (& str)]
  [name-id : i64]
  [holder-source-id : i64]) : sym_i64_env.SymI64Env
  (sym_i64_env.sym-i64-bind-id seen name-id holder-source-id))

(define (compiler-load-reachable-path-add!
  [out : (&mut ast.AstDeclPathList)]
  [added : (&mut load_path_map.Map)]
  [path : (& str)]) : unit
  (let
    [normalized : String (compiler-load-normalize-path path)]
    (unless
      (load_path_map.contains-borrowed? added (& normalized))
      (load_path_map.insert-ref! added (string.copy (& normalized)) 1)
      (ast.ast-decl-path-list-push-with-owner-and-provenance-id
        out
        normalized
        -1
        -1))))

;; Some reachable modules have no declarations under the production cfg.
;; Their module holders still identify the source for preflight.
(define (compiler-load-package-reachable-paths
  [entry : (& str)]
  [paths : (& ast.AstDeclPathList)]
  [seen : sym_i64_env.SymI64Env]) : ast.AstDeclPathList
  (let
    [out : ast.AstDeclPathList (ast.ast-decl-path-list-new)]
    [added : load_path_map.Map (load_path_map.with-capacity 64)]
    [last-path : String ""]
    [cursor : sym_i64_env.SymI64Env seen]
    [done : bool false]
    (for [index (iterator.range 0 (ast.ast-decl-path-list-len paths))]
      (let
        [path : String (ast.ast-decl-path-list-get paths index "")]
        (unless
          (string.eq path last-path)
          (compiler-load-reachable-path-add! (&mut out) (&mut added) (& path))
          (set! last-path path))))
    (compiler-load-reachable-path-add! (&mut out) (&mut added) entry)
    (while (not done)
      (match (sym_i64_env.sym-i64-view cursor)
        [(SymI64ViewNil) (set! done true)]
        [(SymI64ViewBind _ holder rest)
          ;; Value 1 is a dedup marker. Larger values are source-path ids.
          (when
            (> holder 1)
            (let
              [holder-path : String (ci.intern-str holder)]
              (unless
                (compiler-load-synthetic-provenance-path? (& holder-path))
                (compiler-load-reachable-path-add!
                  (&mut out)
                  (&mut added)
                  (& holder-path)))))
          (set! cursor rest)]))
    out))

(define (compiler-load-duplicate-module-diagnostic [path : String])
  (:cold) : (Box cdiag.CompilerDiagnostic)
  (box
    (cdiag.compiler-diagnostic-load
      DuplicateModule
      (cdiag.compiler-diagnostic-at-start
        path
        "compiler-load: duplicate module declaration"))))

;; Body identities share one source-file namespace, including bodies under
;; different parents. A later flat marker cannot reopen an earlier body.
;; The set is scratch-owned and never escapes module-identity validation.
(define (compiler-load-module-bodies-duplicate?
  [decls : (& decls ast.AstDeclList)]
  [bodies : (&mut bodies load_i64_i64_map.Map)]) : bool
  (for [index (iterator.range 0 (ast.ast-decl-list-len decls))]
    (match (ast.ast-decl-list-ref-borrowed decls index)
      [(Module name)
        (when (load_i64_i64_map.contains? bodies name) (return true))]
      [(ModuleBody name body)
        (when (load_i64_i64_map.contains? bodies name) (return true))
        (load_i64_i64_map.insert-ref! bodies name 1)
        (when
          (compiler-load-module-bodies-duplicate? (& (deref body)) bodies)
          (return true))]
      [_ unit]))
  false)

(define (compiler-load-decls-module-id-loop
  [path : String]
  [decls : (& ast.AstDeclList)]
  [fallback : String]
  [fallback-id : i64]
  [found : CompilerLoadMaybeModuleId]) : ResultCompilerLoadModuleId
  (match (ast.ast-decl-list-step decls)
    [(Nil)
      (match found
        [(CompilerLoadNoModuleId) (Ok fallback fallback-id)]
        [(CompilerLoadSomeModuleId name name-id) (Ok name name-id)])]
    [(Cons decl rest)
      (let
        [rest : ast.AstDeclList rest]
        (match decl
          [(Module name)
            (match found
              [(CompilerLoadNoModuleId)
                (compiler-load-decls-module-id-loop
                  path
                  (& rest)
                  fallback
                  fallback-id
                  (CompilerLoadSomeModuleId (ci.intern-str name) name))]
              [(CompilerLoadSomeModuleId _ _)
                (Err (compiler-load-duplicate-module-diagnostic path))])]
          [_
            (compiler-load-decls-module-id-loop
              path
              (& rest)
              fallback
              fallback-id
              found)]))]))

(define (compiler-load-decls-module-id
  [path : String]
  [decls : (& ast.AstDeclList)]
  [fallback-id : i64]) : ResultCompilerLoadModuleId
  (let
    [fallback : String
      (compiler-load-canonical-module-id-from-path (string.copy path))]
    (compiler-load-decls-module-id-with-fallback
      path
      decls
      fallback
      fallback-id)))

(define (compiler-load-decls-module-id-with-fallback
  [path : String]
  [decls : (& ast.AstDeclList)]
  [fallback : String]
  [fallback-id : i64]) : ResultCompilerLoadModuleId
  (let
    [has-body : bool false]
    (for [index (iterator.range 0 (ast.ast-decl-list-len decls))]
      (match (ast.ast-decl-list-ref-borrowed decls index)
        [(ModuleBody _ _)
          (set! has-body true)
          (break)]
        [_ unit]))
    (if (and
      has-body
      (with-scratch
        (let
          [bodies : load_i64_i64_map.Map (load_i64_i64_map.new)]
          (compiler-load-module-bodies-duplicate? decls (&mut bodies)))))
      (Err (compiler-load-duplicate-module-diagnostic path))
      (compiler-load-decls-module-id-loop
        path
        decls
        fallback
        fallback-id
        CompilerLoadNoModuleId))))

(define (compiler-load-check-expected-module
  [path : (& str)]
  [expected : ast.AstMaybeModuleName]
  [actual : String]
  [actual-id : i64]) : ResultCompilerLoadModuleId
  (match expected
    [(No) (Ok actual actual-id)]
    [(Some want)
      (let
        [checked-actual-id : i64
          (if (>= actual-id 0)
            actual-id
            (compiler-load-parse-context-name-id (string.copy actual)))]
        (if (= want checked-actual-id)
          (Ok actual checked-actual-id)
          (Err
            (box
              (cdiag.compiler-diagnostic-load
                ModuleIdentity
                (cdiag.compiler-diagnostic-at-start
                  (string.copy path)
                  (str_cat.str-cat
                    "compiler-load: import expected module "
                    (ci.intern-str want)
                    " but loaded "
                    actual)))))))]))

(define (compiler-load-no-expected-module? [expected : ast.AstMaybeModuleName]) : bool
  (match expected
    [(No) true]
    [(Some _) false]))

(define (compiler-load-module-fallback-id-for-parse
  [fallback : (& str)]
  [expected : ast.AstMaybeModuleName]) : i64
  (let
    [fallback-id : i64 (compiler-load-parse-context-name-id fallback)]
    (match expected
      [(Some module-id)
        (if (= module-id fallback-id)
          module-id
          fallback-id)]
      [(No) fallback-id])))

(define (compiler-load-parse-identity
  [path : (& str)]
  [module-fallback : (& str)]
  [expected : ast.AstMaybeModuleName]) : CompilerLoadParseIdentity
  (CompilerLoadParseIdentity
    (compiler-load-source-path-id path)
    (compiler-load-module-fallback-id-for-parse module-fallback expected)
    cbi.compiler-builtin-id-fix-empty))

(define (compiler-load-seen-path-key-id
  [source-path-id : i64]
  [context-module-id : i64]) : i64
  (ci.intern-composite-pair-id source-path-id context-module-id))

(define (compiler-load-tl-path? [path : (& path str)]) : bool
  (let
    [n : i64 (string.string-length path)]
    (and (>= n 3) (string.eq (string.substring path (- n 3) 3) ".tl"))))

(define (compiler-load-strip-tl-extension [path : String]) : String
  (if (compiler-load-tl-path? (& path))
    (string.substring path 0 (- (string.string-length path) 3))
    path))

(define (compiler-load-module-id-from-path-text [path : (& path str)]) : String
  (let
    [normalized : String
      (compiler-load-strip-tl-extension (compiler-load-normalize-path path))]
    [n : i64 (string.string-length normalized)]
    [out : String ""]
    (for [i (iterator.range 0 n)]
      (let
        [c : char (string.string-ref normalized i)]
        (if (compiler-load-path-separator? c)
          (set! out (str_cat.str-cat out "." ""))
          (set! out (str_cat.str-cat out (string.substring normalized i 1) "")))))
    out))

(define (compiler-load-canonical-module-id-from-path [path : (& path str)]) : String
  (compiler-load-module-id-from-path-text path))

(define (compiler-load-root-relative-path
  [root : (& root str)]
  [path : (& path str)]) : String
  (let
    [normalized-path : String (compiler-load-normalize-path path)]
    [prefix : String (compiler-load-root-prefix root)]
    [prefix-len : i64 (string.string-length prefix)]
    [path-len : i64 (string.string-length normalized-path)]
    (if (and
      (> prefix-len 0)
      (compiler-load-string-prefix-at? normalized-path prefix 0))
      (string.substring normalized-path prefix-len (- path-len prefix-len))
      normalized-path)))

;; Dotted imports carry their canonical module identity directly. Macro imports
;; are expanded before resolution and retain the resolved-path fallback here.
(define (compiler-load-canonical-module-id-from-import-rooted
  [kind : ast.AstImportKind]
  [import-path : String]
  [resolved-path : (& str)]
  [_ : (& str)]) : String
  (match kind
    [(or (Module) (ModuleAll) (ModuleItem _)) import-path]
    [_ (compiler-load-canonical-module-id-from-path resolved-path)]))

(define (compiler-load-canonical-module-id-from-import
  [kind : ast.AstImportKind]
  [import-path : String]
  [resolved-path : (& str)]) : String
  (compiler-load-canonical-module-id-from-import-rooted
    kind
    import-path
    resolved-path
    ""))

;; Linkage ownership for a moduleless entry follows its path relative to the
;; entry root.
(define (compiler-load-decl-owner-id-from-root
  [root : (& str)]
  [path : (& str)]) : i64
  (let
    [normalized-path : String (compiler-load-normalize-path path)]
    [prefix : String (compiler-load-root-prefix root)]
    [prefix-len : i64 (string.string-length prefix)]
    [path-len : i64 (string.string-length normalized-path)]
    [relative : String
      (if (and
        (> prefix-len 0)
        (compiler-load-string-prefix-at? normalized-path prefix 0))
        (string.substring normalized-path prefix-len (- path-len prefix-len))
        normalized-path)]
    (ci.intern-generated-canonical-name
      (compiler-load-module-id-from-path-text relative))))

(define (compiler-load-canonical-source-module-from-import
  [kind : ast.AstImportKind]
  [import-path : String]
  [resolved-path : (& str)]
  [_ : ast.AstMaybeModuleName]
  [_ : (& str)]) : String
  (let
    [fallback : String
      (compiler-load-canonical-module-id-from-import
        kind
        import-path
        resolved-path)]
    fallback))

(define (compiler-load-decls-source-module [decls : (& ast.AstDeclList)]) : String
  (match (ast.ast-decl-list-step decls)
    [(Nil) ""]
    [(Cons decl rest)
      (let
        [rest : ast.AstDeclList rest]
        (match decl
          [(Module name) (ci.intern-str name)]
          [_ (compiler-load-decls-source-module (& rest))]))]))

(define (compiler-load-decls-source-module-id [decls : (& ast.AstDeclList)]) : i64
  (match (ast.ast-decl-list-step decls)
    [(Nil) cbi.compiler-builtin-id-fix-empty]
    [(Cons decl rest)
      (let
        [rest : ast.AstDeclList rest]
        (match decl
          [(Module name) name]
          [_ (compiler-load-decls-source-module-id (& rest))]))]))

(define (compiler-load-decls-source-module-or
  [decls : (& ast.AstDeclList)]
  [fallback : String]) : String
  (match (ast.ast-decl-list-step decls)
    [(Nil) fallback]
    [(Cons decl rest)
      (let
        [rest : ast.AstDeclList rest]
        (match decl
          [(Module name) (ci.intern-str name)]
          [_ (compiler-load-decls-source-module-or (& rest) fallback)]))]))

;; Tag-only predicate: an index cursor reads the tag word through a borrow
;; instead of copying a 104 B row and a 144 B step result per declaration.
(define (compiler-load-decl-list-has-module?
  [decls : (& decls ast.AstDeclList)]) : bool
  (let
    [count : i64 (ast.ast-decl-list-len (& decls))]
    [index : i64 0]
    [found : bool false]
    (while (and (not found) (< index count))
      (match (ast.ast-decl-list-ref-borrowed (& decls) index)
        [(Module _) (set! found true)]
        [_ unit])
      (+= index 1))
    found))

(define (compiler-load-decl-list-has-module-id?
  [decls : (& ast.AstDeclList)]
  [want : i64]) : bool
  (let
    [count : i64 (ast.ast-decl-list-len decls)]
    (for [index (iterator.range 0 count)]
      (let
        [decl : ast.AstDecl
          (ast.ast-decl-list-get decls index (ast.ast-decl-fallback))]
        (match decl
          [(Module name) (when (= name want) (return true))]
          [(ModuleBody name body-box)
            (when
              (or
                (= name want)
                (compiler-load-decl-list-has-module-id?
                  (& (deref body-box))
                  want))
              (return true))]
          [_ unit])))
    false))

(define (compiler-load-contextual-moduleless-decls
  [decls : ast.AstDeclList]
  [source-module : (& str)]
  [source-module-id : i64]) : ast.AstDeclList
  (if (and
    (> (string.string-length source-module) 0)
    (not (compiler-load-decl-list-has-module? decls)))
    (compiler-load-decl-list-prepend
      (& (ast.ast-decl-module-id source-module-id))
      decls)
    decls))

(define (compiler-load-seen-module-with-paths
  [path : (& str)]
  [path-id : i64]
  [_ : (& str)]
  [module-name-id : i64]
  [decls : (& ast.AstDeclList)]
  [seen : sym_i64_env.SymI64Env]) : ResultCompilerLoadWithPaths
  (if (compiler-load-decl-list-has-module? decls)
    (Ok
      (ast.ast-decl-cons
        (& (ast.ast-decl-module-id module-name-id))
        (& (ast.ast-decl-list-new)))
      (ast.ast-decl-path-list-prepend-builder-with-owner-id
        (string.copy path)
        path-id
        (ast.ast-decl-path-list-new))
      (ast.ast-decl-module-cons-id
        module-name-id
        (& (ast.ast-decl-module-list-new)))
      seen)
    (Ok
      (ast.ast-decl-list-new)
      (ast.ast-decl-path-list-new)
      (ast.ast-decl-module-list-new)
      seen)))

(define (compiler-load-after-import-expected-module
  [state : (& CompilerLoadSessionState)]
  [source-path-id : i64]
  [kind : ast.AstImportKind]
  [expected : ast.AstMaybeModuleName]
  [_ : ast.AstMaybeImportAlias]
  [imported-decls : (& ast.AstDeclList)]) : ast.AstMaybeModuleName
  (match kind
    [(or (Module) (ModuleAll) (ModuleItem _))
      (match (compiler-load-session-state-surface-summary-find-source
        state
        source-path-id)
        [(CompilerLoadSomeSurfaceSummary summary)
          (Some summary.declaration-module-id)]
        [(CompilerLoadNoSurfaceSummary)
          (if (compiler-load-decl-list-has-module? imported-decls)
            (Some (compiler-load-decls-source-module-id imported-decls))
            expected)])]
    [_ expected]))

(define (compiler-load-after-import-alias
  [_ : (& CompilerLoadSessionState)]
  [_ : i64]
  [_ : ast.AstImportKind]
  [_ : ast.AstMaybeModuleName]
  [alias : ast.AstMaybeImportAlias]
  [_ : (& ast.AstDeclList)]) : ast.AstMaybeImportAlias
  alias)

(define (compiler-load-dotted-import-alias-key
  [module-id : i64]
  [alias-id : i64]) : i64
  (ci.intern-composite-pair-id module-id alias-id))

(define (compiler-load-import-alias-collision-result
  [path : String]
  [span : ast.AstSourceSpan]
  [alias : i64]
  [first-module : i64]
  [second-module : i64]) : ResultCompilerLoadAliasCheck
  (Err
    (box
      (cdiag.compiler-diagnostic-load
        AmbiguousImport
        (cdiag.compiler-diagnostic-from-ast-span
          path
          span
          (str_cat.str-cat
            "compiler-load: ambiguous import alias '"
            (str_cat.str-cat
              (ci.intern-str alias)
              (str_cat.str-cat
                "' between '"
                (str_cat.str-cat
                  (ci.intern-str first-module)
                  (str_cat.str-cat
                    "' and '"
                    (str_cat.str-cat
                      (ci.intern-str second-module)
                      "'; use distinct aliases or qualified access")))))))))))

;; Parsed sources and fully expanded programs share this namespace rule. The
;; expected module is the loader's canonical identity; paths are diagnostic
;; provenance, never alias identities. Temporary bindings live for this scan.
(define (compiler-load-check-dotted-import-aliases-with-paths
  [fallback-path : String]
  [decls : (& ast.AstDeclList)]
  [paths : (& ast.AstDeclPathList)]) : ResultCompilerLoadAliasCheck
  (let
    [seen : load_i64_i64_map.Map (load_i64_i64_map.with-capacity 64)]
    [current-module : i64 (compiler-load-decls-source-module-id decls)]
    [count : i64 (ast.ast-decl-list-len decls)]
    (for [index (iterator.range 0 count)]
      (let
        [decl : ast.AstDecl
          (ast.ast-array-shared-view decls.slots (+ decls.offset index))]
        (match decl
          [(Module name) (set! current-module name)]
          [(Import _ (Spec (Module) import-name expected (Some alias) span))
            ;; An empty generated-module marker means unqualified import,
            ;; not a user-visible dotted alias. Its names have their own
            ;; collision policy; distinct unqualified modules are valid.
            (unless
              (= alias cbi.compiler-builtin-id-fix-empty)
              (let
                [key : i64
                  (compiler-load-dotted-import-alias-key current-module alias)]
                [source-module : i64
                  (match expected
                    [(Some name) name]
                    [(No) (ci.intern import-name)])]
                (match (load_i64_i64_map.get (& seen) key)
                  [(LookupFound prior)
                    ;; Re-importing one module under the same alias is
                    ;; idempotent, including replayed generated imports.
                    (unless
                      (= prior source-module)
                      (return
                        (compiler-load-import-alias-collision-result
                          (ast.ast-decl-path-list-get paths index fallback-path)
                          (__tl-box-place span)
                          alias
                          prior
                          source-module)))]
                  [(LookupMissing)
                    (load_i64_i64_map.insert-ref! (&mut seen) key source-module)])))]
          [_ unit])))
    (Ok)))

(define (compiler-load-check-dotted-import-aliases
  [path : String]
  [decls : (& ast.AstDeclList)]
  [_source-module : (& str)]) : ResultCompilerLoadAliasCheck
  (compiler-load-check-dotted-import-aliases-with-paths
    path
    decls
    (& (ast.ast-decl-path-list-new))))

;; `local-index` is the declaration index when the binding is the importing
;; module's own declaration, and -1 for an import.
(define (compiler-load-unqualified-import-note
  [state : (&mut state CompilerLoadUnqualifiedImportState)]
  [importer-module : i64]
  [local-name : i64]
  [source-module : i64]
  [source-item : i64]
  [local-index : i64]
  [path : String]
  [span : ast.AstSourceSpan]) : CompilerLoadUnqualifiedImportStep
  (let
    [key : i64 (ci.intern-composite-pair-id importer-module local-name)]
    [source-id : i64 (ci.intern-composite-pair-id source-module source-item)]
    (match (load_i64_i64_map.get (& state.source-ids) key)
      [(LookupFound prior-source-id)
        (if (= prior-source-id source-id)
          (Ok)
          (Collision
            (CompilerLoadUnqualifiedImportCollision
              (ci.intern-str local-name)
              (ci.intern-str
                (match (load_i64_i64_map.get (& state.source-modules) key)
                  [(LookupFound prior-module) prior-module]
                  [(LookupMissing) cbi.compiler-builtin-id-fix-empty]))
              (ci.intern-str source-module)
              path
              span
              (match (load_i64_i64_map.get (& state.local-decls) key)
                [(LookupFound prior-index) prior-index]
                [(LookupMissing) -1]))))]
      [(LookupMissing)
        (load_i64_i64_map.insert-ref! (&mut state.source-ids) key source-id)
        (load_i64_i64_map.insert-ref!
          (&mut state.source-modules)
          key
          source-module)
        (when
          (>= local-index 0)
          (load_i64_i64_map.insert-ref!
            (&mut state.local-decls)
            key
            local-index))
        (Ok)])))

(define (compiler-load-unqualified-import-note-variants
  [state : (&mut state CompilerLoadUnqualifiedImportState)]
  [importer-module : i64]
  [source-module : i64]
  [variants : (& variants ast.AstVariantDefList)]
  [local-index : i64]
  [path : String]
  [span : ast.AstSourceSpan]) : CompilerLoadUnqualifiedImportStep
  (for [index (iterator.range 0 (ast.ast-variant-def-list-len variants))]
    (match (ast.ast-variant-def-list-get
      variants
      index
      (ast.ast-variant-def-fallback))
      [(Def name _ _)
        (match (compiler-load-unqualified-import-note
          state
          importer-module
          name
          source-module
          name
          local-index
          (owned_view.compiler-owned-shared-view path)
          span)
          [(Ok) unit]
          [(Collision collision) (return (Collision collision))])]))
  (Ok))

(define (compiler-load-unqualified-import-note-decl
  [state : (&mut state CompilerLoadUnqualifiedImportState)]
  [importer-module : i64]
  [source-module : i64]
  [decl : (& ast.AstDecl)]
  [local-index : i64]
  [path : String]
  [span : ast.AstSourceSpan]) : CompilerLoadUnqualifiedImportStep
  (match (ast.ast-decl-unwrapped decl)
    [(or (Def _ name _ _) (DefFn _ name _ _ _ _) (DefMacro _ name _ _ _)
         (DefDispatch _ name _) (Extern _ name _ _ _) (DefStruct _ name _ _ _)
         (DefStructLifetimes _ name _ _ _ _))
      (compiler-load-unqualified-import-note
        state
        importer-module
        name
        source-module
        name
        local-index
        path
        span)]
    [(or (DefEnum _ name _ variants) (DefEnumLifetimes _ name _ _ variants))
      (match (compiler-load-unqualified-import-note
        state
        importer-module
        name
        source-module
        name
        local-index
        (owned_view.compiler-owned-shared-view path)
        span)
        [(Ok)
          (compiler-load-unqualified-import-note-variants
            state
            importer-module
            source-module
            (& variants)
            local-index
            path
            span)]
        [(Collision collision) (Collision collision)])]
    [_ (Ok)]))

(define (compiler-load-unqualified-import-note-wildcard
  [state : (&mut state CompilerLoadUnqualifiedImportState)]
  [decls : (& decls ast.AstDeclList)]
  [importer-module : i64]
  [source-module : i64]
  [path : String]
  [span : ast.AstSourceSpan]) : CompilerLoadUnqualifiedImportStep
  (let
    [cur-module : i64 cbi.compiler-builtin-id-fix-empty]
    [count : i64 (ast.ast-decl-list-len decls)]
    (for [index (iterator.range 0 count)]
      (let
        [decl : (& decls ast.AstDecl)
          (& (array-ref decls.slots (+ decls.offset index)))]
        (match decl
          [(Module next-module) (set! cur-module next-module)]
          [_
            (when
              (= cur-module source-module)
              (match (compiler-load-unqualified-import-note-decl
                state
                importer-module
                source-module
                decl
                -1
                (owned_view.compiler-owned-shared-view path)
                span)
                [(Ok) unit]
                [(Collision collision) (return (Collision collision))]))])))
    (Ok)))

;; Note the declarations of every module that imports unqualified names, so an
;; import that binds one of the module's own names is a collision whichever
;; comes first. A module's own declarations of a name share one source, so
;; noting them never collides. Both walks read declaration tags in place; a row
;; is copied only inside a module with unqualified imports, and a program
;; without such imports skips the second walk.
(define (compiler-load-unqualified-import-note-locals
  [state : (&mut state CompilerLoadUnqualifiedImportState)]
  [decls : (& decls ast.AstDeclList)]) : unit
  (let
    [importers : load_i64_i64_map.Map (load_i64_i64_map.with-capacity 16)]
    [any-importer : bool false]
    [in-importer : bool false]
    [cur-module : i64 cbi.compiler-builtin-id-fix-empty]
    [count : i64 (ast.ast-decl-list-len decls)]
    (for [index (iterator.range 0 count)]
      (match (ast.ast-decl-list-ref-borrowed decls index)
        [(Module _)
          (set!
            cur-module
            (ast.ast-decl-list-module-id-at
              decls
              index
              cbi.compiler-builtin-id-fix-empty))]
        [(or (Import _ (Spec (ModuleAll) _ (Some _) _ _))
             (Import _ (Spec (ModuleItem _) _ (Some _) (Some _) _)))
          (load_i64_i64_map.insert-ref! (&mut importers) cur-module 1)
          (set! any-importer true)]
        [_ unit]))
    (when
      any-importer
      (set! cur-module cbi.compiler-builtin-id-fix-empty)
      (set!
        in-importer
        (match (load_i64_i64_map.get (& importers) cur-module)
          [(LookupFound _) true]
          [(LookupMissing) false]))
      (for [index (iterator.range 0 count)]
        (match (ast.ast-decl-list-ref-borrowed decls index)
          [(Module _)
            (set!
              cur-module
              (ast.ast-decl-list-module-id-at
                decls
                index
                cbi.compiler-builtin-id-fix-empty))
            (set!
              in-importer
              (match (load_i64_i64_map.get (& importers) cur-module)
                [(LookupFound _) true]
                [(LookupMissing) false]))]
          [_
            (when
              in-importer
              (match (compiler-load-unqualified-import-note-decl
                state
                cur-module
                cur-module
                (& (ast.ast-decl-list-get decls index (ast.ast-decl-fallback)))
                index
                ""
                (ast.ast-decl-span-fallback))
                [(or (Ok) (Collision _)) unit]))])))))

(define (compiler-load-unqualified-import-collision-message
  [collision : (& CompilerLoadUnqualifiedImportCollision)])
  (:cold) : String
  (str_cat.str-cat
    "compiler-load: ambiguous unqualified import '"
    (str_cat.str-cat
      collision.name
      (str_cat.str-cat
        "' between modules '"
        (str_cat.str-cat
          collision.first-module
          (str_cat.str-cat
            "' and '"
            (str_cat.str-cat
              collision.second-module
              "'; use explicit selected aliases or qualified access")))))))

;; Declarations before the first module marker belong to an entry file
;; without a `module` form, whose identity is empty.
(define (compiler-load-unqualified-import-local-collision-message
  [collision : (& CompilerLoadUnqualifiedImportCollision)]) : String
  (str_cat.str-cat
    "compiler-load: unqualified import '"
    (str_cat.str-cat
      (string.copy (& collision.name))
      (str_cat.str-cat
        "' from module '"
        (str_cat.str-cat
          collision.second-module
          (str_cat.str-cat
            "' collides with the declaration of '"
            (str_cat.str-cat
              collision.name
              (if (= (string.string-length collision.first-module) 0)
                "' in the entry module"
                (str_cat.str-cat
                  "' in module '"
                  (str_cat.str-cat collision.first-module "'"))))))))))

;; The import is the primary span. An import that collides with the importing
;; module's own declaration also labels that declaration when the parser
;; recorded its span.
(define (compiler-load-unqualified-import-collision-result
  [pool : (& pool ast.AstExprNodePoolState)]
  [collision : CompilerLoadUnqualifiedImportCollision]
  [decls : (& decls ast.AstDeclList)]
  [paths : (& paths ast.AstDeclPathList)]) : ResultCompilerLoadAliasCheck
  (if (< collision.local-index 0)
    (let
      [message : String
        (compiler-load-unqualified-import-collision-message (& collision))]
      (Err
        (box
          (cdiag.compiler-diagnostic-load
            AmbiguousImport
            (cdiag.compiler-diagnostic-from-ast-span
              collision.path
              collision.span
              message)))))
    (let
      [diag : cdiag.CompilerDiagnostic
        (cdiag.compiler-diagnostic-with-help
          (&
            (cdiag.compiler-diagnostic-load
              AmbiguousImport
              (cdiag.compiler-diagnostic-from-ast-span
                (owned_view.compiler-owned-shared-view collision.path)
                collision.span
                (compiler-load-unqualified-import-local-collision-message
                  (& collision)))))
          "alias the import with `as`, rename the declaration, or import the module and use qualified access")]
      (Err
        (box
          (match (parser.compiler-parse-decl-span
            pool
            decls
            collision.local-index)
            [(Some span)
              (cdiag.compiler-diagnostic-with-secondary
                (& diag)
                (cdiag.CompilerDiagnosticSpan
                  (ast.ast-decl-path-list-get
                    paths
                    collision.local-index
                    (owned_view.compiler-owned-shared-view collision.path))
                  (ast.ast-source-span-start-line span)
                  (ast.ast-source-span-start-col span)
                  (ast.ast-source-span-end-line span)
                  (ast.ast-source-span-end-col span))
                (CompilerDiagnosticSomeString
                  (str_cat.str-cat
                    "'"
                    (str_cat.str-cat collision.name "' is declared here"))))]
            [(None) diag]))))))

(defenum CompilerLoadSelectedImportPolicy
  (ImportCollisionsOnly)
  (PendingSelectedImports)
  (CompleteSelectedImports))

(define (compiler-load-check-unqualified-imports
  [fallback-path : String]
  [decls : (& ast.AstDeclList)]
  [paths : (& paths ast.AstDeclPathList)]
  [selected-policy : CompilerLoadSelectedImportPolicy]) : ResultCompilerLoadAliasCheck
  (compiler-load-check-unqualified-imports-in-pool
    (& (ast.ast-node-pool-state-capture))
    fallback-path
    decls
    paths
    selected-policy))

(define (compiler-load-check-unqualified-imports-in-pool
  [pool : (& pool ast.AstExprNodePoolState)]
  [fallback-path : String]
  [decls : (& ast.AstDeclList)]
  [paths : (& paths ast.AstDeclPathList)]
  [selected-policy : CompilerLoadSelectedImportPolicy]) : ResultCompilerLoadAliasCheck
  (let
    [state : CompilerLoadUnqualifiedImportState
      (CompilerLoadUnqualifiedImportState
        (load_i64_i64_map.with-capacity 64)
        (load_i64_i64_map.with-capacity 64)
        (load_i64_i64_map.with-capacity 64))]
    [cur-module : i64 cbi.compiler-builtin-id-fix-empty]
    [count : i64 (ast.ast-decl-list-len decls)]
    (compiler-load-unqualified-import-note-locals (&mut state) decls)
    (for [index (iterator.range 0 count)]
      (let
        [decl : ast.AstDecl
          (ast.ast-array-shared-view decls.slots (+ decls.offset index))]
        [path : String
          (ast.ast-decl-path-list-get
            (& paths)
            index
            (owned_view.compiler-owned-shared-view fallback-path))]
        (match decl
          [(Module next-module) (set! cur-module next-module)]
          [(Import _ (Spec (ModuleAll) _ (Some source-module) _ span))
            (match (compiler-load-unqualified-import-note-wildcard
              (&mut state)
              decls
              cur-module
              source-module
              path
              (__tl-box-place span))
              [(Ok) unit]
              [(Collision collision)
                (return
                  (compiler-load-unqualified-import-collision-result
                    pool
                    collision
                    decls
                    paths))])]
          [(Import
            _
            (Spec
              (ModuleItem source-item)
              _
              (Some source-module)
              (Some alias)
              span))
            (when
              (match selected-policy
                [(ImportCollisionsOnly) false]
                [(PendingSelectedImports)
                  (not
                    (compiler-load-selected-item-present-or-pending?
                      (ModuleItem source-item)
                      (Some source-module)
                      decls))]
                [(CompleteSelectedImports)
                  (not
                    (compiler-load-selected-item-present?
                      (ModuleItem source-item)
                      (Some source-module)
                      decls))])
              (return
                (Err
                  (box
                    (cdiag.compiler-diagnostic-load
                      SelectedItem
                      (cdiag.compiler-diagnostic-from-ast-span
                        path
                        (__tl-box-place span)
                        (compiler-load-missing-selected-item-message
                          (ci.intern-str source-module)
                          (ModuleItem source-item))))))))
            (match (compiler-load-unqualified-import-note
              (&mut state)
              cur-module
              alias
              source-module
              source-item
              -1
              path
              (__tl-box-place span))
              [(Ok) unit]
              [(Collision collision)
                (return
                  (compiler-load-unqualified-import-collision-result
                    pool
                    collision
                    decls
                    paths))])]
          [_ unit])))
    (Ok)))

;; Loading checks namespace collisions while declarations may still contain
;; generators. Only the completed expansion can require every selected item to
;; be present in the final declaration view, including previously loaded modules.
(define (compiler-load-check-unqualified-import-collisions
  [fallback-path : String]
  [decls : (& ast.AstDeclList)]
  [paths : (& paths ast.AstDeclPathList)]) : ResultCompilerLoadAliasCheck
  (compiler-load-check-unqualified-imports
    fallback-path
    decls
    paths
    ImportCollisionsOnly))

(define (compiler-load-check-expanded-unqualified-imports
  [fallback-path : String]
  [decls : (& ast.AstDeclList)]
  [paths : (& ast.AstDeclPathList)]) : ResultCompilerLoadAliasCheck
  (compiler-load-check-unqualified-imports
    fallback-path
    decls
    paths
    CompleteSelectedImports))

(define (compiler-load-session-state-surface-summary-owner-arena
  [state : (& state CompilerLoadSessionState)]) : i64
  (array-ref state.surface-summary-owner-arena 0))

(define (compiler-load-session-state-surface-summary-owner-arena-ensure!
  [state : (& state CompilerLoadSessionState)]) : i64
  (let
    [owner : i64
      (compiler-load-session-state-surface-summary-owner-arena (& state))]
    (if (> owner 0)
      owner
      (let
        [fresh : i64 (compiler-load-cache-arena-make)]
        (owned_view.compiler-owned-cell-set!
          state.surface-summary-owner-arena
          0
          fresh)
        fresh))))

;; Moves whenever a surface-summary list loses or reorders entries: a reset or
;; a source removal. An append keeps every earlier summary at its physical
;; index, so it changes only the count. Readers that index summaries by
;; position (the typechecker's macro surface index) rebuild when this moves.
;; It is process-wide and only ever grows, so a reader that also keys on its
;; session and count never mistakes one list for another.
(define compiler-load-surface-summaries-epoch : i64
  0)

(define (compiler-load-surface-summaries-epoch-bump!) : unit
  (+= compiler-load-surface-summaries-epoch 1))

(define (compiler-load-surface-summaries-epoch-value) : i64
  compiler-load-surface-summaries-epoch)

;; The owner arena of the active load session, which identifies it.
(define (compiler-load-active-session-owner-arena) : i64
  (__tl-project-field
    (compiler-load-active-session-state-shared-view)
    owner-arena))

(define (compiler-load-session-state-surface-summaries-reset!
  [state : (& state CompilerLoadSessionState)]) : unit
  (compiler-load-surface-summaries-epoch-bump!)
  (let
    [payload-owner : i64
      (compiler-load-session-state-surface-summary-owner-arena (& state))]
    ;; Unpublish every summary before retiring the payload arena. Rebuild the
    ;; empty descriptor in the stable session owner so the state never keeps
    ;; a handle into the destroyed generation between batch entries.
    (in-arena
      (unsafe
        (arena.from-raw-handle state.owner-arena))
      (owned_view.compiler-owned-cell-set!
        state.surface-summaries
        0
        (compiler-load-surface-summary-list-empty))
      (owned_view.compiler-owned-cell-set!
        state.lazy-import-skip-record-count
        0
        0))
    (owned_view.compiler-owned-cell-set! state.surface-summary-owner-arena 0 0)
    (when
      (> payload-owner 0)
      (if (= (arena.tl_arena_current) payload-owner)
        (unsafe
          (arena.tl_arena_set state.owner-arena))
        unit)
      (compiler-load-cache-arena-destroy! payload-owner))))

(define (compiler-load-surface-summaries-reset!) : unit
  (compiler-load-session-state-surface-summaries-reset!
    (& compiler-load-active-session-state)))

(define (compiler-load-session-state-surface-summary-load-enter!
  [state : (& CompilerLoadSessionState)]) : unit
  (let
    [depth : i64 (array-ref state.surface-summary-load-depth 0)]
    (if (= depth 0)
      (compiler-load-session-state-surface-summaries-reset! state)
      unit)
    (owned_view.compiler-owned-cell-set!
      state.surface-summary-load-depth
      0
      (+ depth 1))))

(define (compiler-load-surface-summary-load-enter!) : unit
  (compiler-load-session-state-surface-summary-load-enter!
    (& compiler-load-active-session-state)))

(define (compiler-load-session-state-surface-summary-load-exit!
  [state : (& CompilerLoadSessionState)]) : unit
  (owned_view.compiler-owned-cell-set!
    state.surface-summary-load-depth
    0
    (- (array-ref state.surface-summary-load-depth 0) 1)))

(define (compiler-load-surface-summary-load-exit!) : unit
  (compiler-load-session-state-surface-summary-load-exit!
    (& compiler-load-active-session-state)))

;; Partial loads (#7906). A walker that recovers from an independent failure
;; reports it here and keeps returning `Ok`; the depth-0 program frame turns a
;; non-empty buffer into `Err` with its last diagnostic. A module that loaded
;; incompletely may keep its path-dedup bit and surface summary: the bits live
;; in the `seen` env dropped with that `Err`, and summaries reset at the next
;; depth-0 load.
(define (compiler-load-session-state-partial-count
  [state : (& CompilerLoadSessionState)]) : i64
  (cdiag.compiler-diagnostic-list-count
    (& (owned_view.compiler-owned-element-view state.partial-diagnostics 0))))

(define (compiler-load-session-state-partial-report!
  [state : (& CompilerLoadSessionState)]
  [diag : cdiag.CompilerDiagnostic])
  (:cold) : unit
  (let
    [diagnostics : cdiag.CompilerDiagnosticList
      (owned_view.compiler-owned-element-view state.partial-diagnostics 0)]
    (cdiag.compiler-diagnostic-list-push! (&mut diagnostics) diag)
    (owned_view.compiler-owned-cell-set!
      state.partial-diagnostics
      0
      diagnostics)))

;; A module reached twice (a diamond, or a re-parse of a module whose earlier
;; load was incomplete) reports each failure once.
(define (compiler-load-partial-diagnostic-same?
  [left : (& cdiag.CompilerDiagnostic)]
  [right : (& cdiag.CompilerDiagnostic)])
  (:cold) : bool
  (and
    (cdiag.compiler-diagnostic-span-eq? (& left.primary) (& right.primary))
    (cdiag.compiler-diagnostic-maybe-string-eq? (& left.code) (& right.code))
    (string.eq left.message right.message)))

(define (compiler-load-partial-diagnostics-dedup
  [diagnostics : (& cdiag.CompilerDiagnosticList)])
  (:cold) : cdiag.CompilerDiagnosticList
  (let
    [out : cdiag.CompilerDiagnosticList (cdiag.compiler-diagnostic-list-empty)]
    (for [index (iterator.range 0 diagnostics.len)]
      (let
        [diag : cdiag.CompilerDiagnostic
          (cdiag.compiler-diagnostic-list-get diagnostics index)]
        (when
          (not
            (any? [kept (iterator.range 0 out.len)]
              (compiler-load-partial-diagnostic-same?
                (& (cdiag.compiler-diagnostic-list-get (& out) kept))
                (& diag))))
          (cdiag.compiler-diagnostic-list-push! (&mut out) diag))))
    out))

;; Both lists are rebuilt in the stable session owner: a load's arena may be
;; retired before the next load reports, and the state must never keep a
;; handle into a destroyed generation.
(define (compiler-load-session-state-partial-store!
  [state : (& CompilerLoadSessionState)]
  [kept : (& cdiag.CompilerDiagnosticList)])
  (:cold) : unit
  (in-arena
    (unsafe
      (arena.from-raw-handle state.owner-arena))
    (let
      [copy : cdiag.CompilerDiagnosticList
        (cdiag.compiler-diagnostic-list-empty)]
      (for [index (iterator.range 0 kept.len)]
        (cdiag.compiler-diagnostic-list-push!
          (&mut copy)
          (cdiag.compiler-diagnostic-copy-ref
            (& (cdiag.compiler-diagnostic-list-get kept index)))))
      (owned_view.compiler-owned-cell-set!
        state.partial-diagnostics
        0
        (cdiag.compiler-diagnostic-list-empty))
      (owned_view.compiler-owned-cell-set! state.load-diagnostics 0 copy))))

;; Ends a depth-0 program load that reported failures. The load fails with the
;; last deduplicated diagnostic, or with its fatal error appended after them;
;; the whole list is kept until a consumer takes it.
(define (compiler-load-session-state-partial-finish
  [state : (& CompilerLoadSessionState)]
  [loaded : ResultCompilerLoadWithPaths])
  (:cold) : ResultCompilerLoadWithPaths
  (let
    [diagnostics : cdiag.CompilerDiagnosticList
      (compiler-load-partial-diagnostics-dedup
        (& (owned_view.compiler-owned-element-view state.partial-diagnostics 0)))]
    [result : ResultCompilerLoadWithPaths
      (match loaded
        [(Ok _ _ _ _)
          (Err
            (box
              (cdiag.compiler-diagnostic-list-get
                (& diagnostics)
                (- diagnostics.len 1))))]
        [(Err diag)
          (unless
            (compiler-load-partial-diagnostic-same?
              (&
                (cdiag.compiler-diagnostic-list-get
                  (& diagnostics)
                  (- diagnostics.len 1)))
              (__tl-box-place diag))
            (cdiag.compiler-diagnostic-list-push!
              (&mut diagnostics)
              (cdiag.compiler-diagnostic-copy-ref (__tl-box-place diag))))
          (Err diag)])]
    (compiler-load-session-state-partial-store! state (& diagnostics))
    result))

;; The depth-0 program frame's result: a load that reported failures fails.
;; The programs the load parsed are dropped with its frame.
(define (compiler-load-session-state-partial-load-exit
  [state : (& CompilerLoadSessionState)]
  [loaded : ResultCompilerLoadWithPaths]) : ResultCompilerLoadWithPaths
  (compiler-load-session-state-parsed-programs-clear! state)
  (if (> (compiler-load-session-state-partial-count state) 0)
    (compiler-load-session-state-partial-finish state loaded)
    loaded))

;; Takes the failures of the session's last partial load when `diag` -- the
;; diagnostic a load just failed with -- is the last of them, in traversal
;; order without duplicates; otherwise `diag` alone, since that list belongs
;; to an earlier load nobody took it from. Either way the kept list is gone.
(define (compiler-load-session-take-load-diagnostics
  [state : (& CompilerLoadSessionState)]
  [diag : (& cdiag.CompilerDiagnostic)])
  (:cold) : cdiag.CompilerDiagnosticList
  (let
    [kept : cdiag.CompilerDiagnosticList
      (owned_view.compiler-owned-element-view state.load-diagnostics 0)]
    [taken : cdiag.CompilerDiagnosticList
      (if (and
        (> kept.len 0)
        (compiler-load-partial-diagnostic-same?
          (& (cdiag.compiler-diagnostic-list-get (& kept) (- kept.len 1)))
          diag))
        kept
        (cdiag.compiler-diagnostic-list-single
          (cdiag.clone-compiler-diagnostic diag)))]
    (owned_view.compiler-owned-cell-set!
      state.load-diagnostics
      0
      (cdiag.compiler-diagnostic-list-empty))
    taken))

;; Reports an unresolved or unreadable import at the import form; the
;; importer's walk then continues.
(define (compiler-load-session-state-partial-report-import!
  [state : (& CompilerLoadSessionState)]
  [importer-path : (& str)]
  [span : ast.AstSourceSpan]
  [kind : cdiag.CompilerLoadKind]
  [message : String])
  (:cold) : unit
  (compiler-load-session-state-partial-report!
    state
    (cdiag.compiler-diagnostic-load
      kind
      (cdiag.compiler-diagnostic-from-ast-span
        (string.copy importer-path)
        span
        message))))

;; A failure reported below an import carries that import form as an
;; "imported here" span, as a failure returned through it does.
(define (compiler-load-session-state-partial-imported-here
  [state : (& CompilerLoadSessionState)]
  [mark : i64]
  [importer-path : (& str)]
  [span : (& ast.AstSourceSpan)]
  [loaded : ResultCompilerLoadWithPaths]) : ResultCompilerLoadWithPaths
  (when
    (> (compiler-load-session-state-partial-count state) mark)
    (compiler-load-session-state-partial-label-import!
      state
      mark
      importer-path
      (ast.clone-ast-source-span span)))
  loaded)

(define (compiler-load-partial-imported-here
  [mark : i64]
  [importer-path : (& str)]
  [span : (& ast.AstSourceSpan)]
  [loaded : ResultCompilerLoadWithPaths]) : ResultCompilerLoadWithPaths
  (compiler-load-session-state-partial-imported-here
    (& compiler-load-active-session-state)
    mark
    importer-path
    span
    loaded))

(define (compiler-load-session-state-partial-label-import!
  [state : (& CompilerLoadSessionState)]
  [mark : i64]
  [importer-path : (& str)]
  [span : ast.AstSourceSpan])
  (:cold) : unit
  (let
    [diagnostics : cdiag.CompilerDiagnosticList
      (owned_view.compiler-owned-element-view state.partial-diagnostics 0)]
    [origin : cdiag.CompilerDiagnosticSpan
      (cdiag.compiler-diagnostic-primary-span
        (&
          (cdiag.compiler-diagnostic-from-ast-span
            (string.copy importer-path)
            span
            "")))]
    [label : cdiag.CompilerDiagnosticMaybeString
      (cdiag.CompilerDiagnosticSomeString "imported here")]
    [labeled : cdiag.CompilerDiagnosticList
      (cdiag.compiler-diagnostic-list-empty)]
    (for [index (iterator.range 0 diagnostics.len)]
      (let
        [diag : cdiag.CompilerDiagnostic
          (cdiag.compiler-diagnostic-list-get (& diagnostics) index)]
        (cdiag.compiler-diagnostic-list-push!
          (&mut labeled)
          (if (< index mark)
            diag
            (cdiag.compiler-diagnostic-with-secondary-if-new
              diag
              (& origin)
              (& label))))))
    (owned_view.compiler-owned-cell-set! state.partial-diagnostics 0 labeled)))

;; An import whose load failed because its source exists neither on disk nor
;; in the embedded stdlib is reported at the import form, and true is
;; returned so the importer's walk continues. `skip` keeps the failure fatal.
(define (compiler-load-session-state-partial-report-missing-import?
  [state : (& CompilerLoadSessionState)]
  [skip : bool]
  [importer-path : (& str)]
  [span : ast.AstSourceSpan]
  [resolved : (& str)])
  (:cold) : bool
  (if (or
    skip
    (compiler-load-module-source-on-disk? state resolved)
    (match (compiler-load-embedded-stdlib-source-for-path
      (& (string.copy resolved)))
      [(CompilerEmbeddedStdlibSomeSource _) true]
      [(CompilerEmbeddedStdlibNoSource) false]))
    false
    (begin
      (compiler-load-session-state-partial-report-import!
        state
        importer-path
        span
        SourceRead
        (str_cat.str-cat
          "compiler-load: cannot read import "
          (string.copy resolved)))
      true)))

;; A file whose fast parse failed is parsed again with the recovery parser,
;; within the ordinary error budget. Malformed top-level forms are reported and
;; dropped and the module is kept as incomplete. The recovered program is never
;; cached. When the recovery parse finds nothing to report, the original
;; failure stands.
(define (compiler-load-session-state-recover-source-program
  [state : (& CompilerLoadSessionState)]
  [path : (& str)]
  [source : (& str)]
  [failure : (Box cdiag.CompilerDiagnostic)]
  [cfgs : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext])
  (:cold) : parser.ResultAstProgramDiagnostic
  (let
    [recovered : parser.ResultAstProgramRecovery
      (parser.parse-ast-source-recovery-diagnostic-with-cfg-and-pools
        (string.copy path)
        source
        cfgs
        pools
        state.invocation-paths.max-errors)]
    [program-diagnostics : (Tuple ast.AstProgram cdiag.CompilerDiagnosticList)
      (match recovered
        [(Parsed program diagnostics) (tuple program (deref diagnostics))]
        [(Fatal diagnostics)
          (tuple (ast.ast-program (ast.ast-decl-list-new)) (deref diagnostics))])]
    [diagnostics : cdiag.CompilerDiagnosticList
      (tuple-ref program-diagnostics 1)]
    (if (= diagnostics.len 0)
      (Err failure)
      (begin
        (for [index (iterator.range 0 diagnostics.len)]
          (compiler-load-session-state-partial-report!
            state
            (cdiag.compiler-diagnostic-list-get (& diagnostics) index)))
        (Ok (tuple-ref program-diagnostics 0))))))

(define (compiler-load-session-state-recover-file-program
  [state : (& CompilerLoadSessionState)]
  [path : (& str)]
  [failure : (Box cdiag.CompilerDiagnostic)]
  [cfgs : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext])
  (:cold) : parser.ResultAstProgramDiagnostic
  (match (compiler-load-session-state-try-read-source-text state path)
    [(OkIoString source)
      (compiler-load-session-state-recover-source-program
        state
        path
        (& source)
        failure
        cfgs
        pools)]
    [(ErrIoString _) (Err failure)]))

(define (compiler-load-session-state-surface-summaries
  [state : (& state CompilerLoadSessionState)]) : CompilerLoadSurfaceSummaryList
  (compiler-load-global-array-element-shared-view state.surface-summaries 0))

(define (compiler-load-surface-summaries) : CompilerLoadSurfaceSummaryList
  (compiler-load-session-state-surface-summaries
    (& compiler-load-active-session-state)))

(define (compiler-load-session-state-lazy-import-skip-count
  [state : (& state CompilerLoadSessionState)]) : i64
  (array-ref state.lazy-import-skip-record-count 0))

(define (compiler-load-session-state-lazy-import-record-skip!
  [state : (& CompilerLoadSessionState)]) : unit
  (owned_view.compiler-owned-cell-set!
    state.lazy-import-skip-record-count
    0
    (+ (compiler-load-session-state-lazy-import-skip-count state) 1)))

(define (compiler-load-lazy-import-record-skip!) : unit
  (compiler-load-session-state-lazy-import-record-skip!
    (& compiler-load-active-session-state)))

(define (compiler-load-surface-summary-source-active?
  [summaries : (& CompilerLoadSurfaceSummaryList)]
  [source-path-id : i64]) : bool
  (for [index
    (iterator.range 0 (compiler-load-surface-summary-list-count summaries))]
    (when
      (=
        (__tl-project-field
          (compiler-load-surface-summary-list-at summaries index)
          source-path-id)
        source-path-id)
      (return true)))
  false)

(define (compiler-load-surface-summary-list-record
  [summaries : CompilerLoadSurfaceSummaryList]
  [summary : CompilerLoadSurfaceSummary]) : CompilerLoadSurfaceSummaryList
  (let
    [len : i64 (compiler-load-surface-summary-list-count summaries)]
    [slots : (__tl_dyn-array CompilerLoadSurfaceSummary) summaries.slots]
    (if (< len (array-length slots))
      unit
      (let
        [capacity : i64
          (if (= (array-length slots) 0)
            1
            (* (array-length slots) 2))]
        [bigger : (__tl_dyn-array CompilerLoadSurfaceSummary)
          (__tl_make-array CompilerLoadSurfaceSummary capacity)]
        (for [index (iterator.range 0 len)]
          (set!
            (array-ref bigger index)
            (owned_view.compiler-owned-element-view slots index)))
        (set! slots bigger)))
    (set! (array-ref slots len) summary)
    (CompilerLoadSurfaceSummaryList slots (+ len 1))))

(define (compiler-load-session-state-record-surface-summary!
  [state : (& state CompilerLoadSessionState)]
  [summary : (& CompilerLoadSurfaceSummary)]) : unit
  (cfg
    compiler-dependency-audit
    (dependency_trace.compiler-dependency-trace
      "source"
      (string.copy (& summary.source-path))))
  (if (compiler-load-surface-summary-source-active?
    (& (compiler-load-session-state-surface-summaries state))
    summary.source-path-id)
    unit
    ;; Generated imports can build summaries while macro scratch is current.
    ;; The lazy-import handoff reads them once after scratch release to distill
    ;; definition-site aliases, so own both the summary payload and the dense
    ;; list growth in the load session's resettable surface-summary arena.
    (let
      [payload-owner : i64
        (compiler-load-session-state-surface-summary-owner-arena-ensure! state)]
      [copy-into-owner? : bool (not (= (arena.tl_arena_current) payload-owner))]
      (in-arena
        (unsafe
          (arena.from-raw-handle payload-owner))
        (let
          [owned : CompilerLoadSurfaceSummary
            (if copy-into-owner?
              (clone-compiler-load-surface-summary summary)
              (owned_view.compiler-owned-reference-shared-view summary))]
          (owned_view.compiler-owned-cell-set!
            state.surface-summaries
            0
            (compiler-load-surface-summary-list-record
              (compiler-load-session-state-surface-summaries state)
              owned)))))))

(define (compiler-load-record-surface-summary!
  [summary : (& CompilerLoadSurfaceSummary)]) : unit
  (compiler-load-session-state-record-surface-summary!
    (& compiler-load-active-session-state)
    summary))

(define (compiler-load-surface-summary-find-source-in
  [summaries : (& CompilerLoadSurfaceSummaryList)]
  [source-path-id : i64]) : CompilerLoadMaybeSurfaceSummary
  (for [index
    (iterator.range 0 (compiler-load-surface-summary-list-count summaries))]
    (let
      [summary : CompilerLoadSurfaceSummary
        (compiler-load-surface-summary-list-at summaries index)]
      (when
        (= summary.source-path-id source-path-id)
        (return (CompilerLoadSomeSurfaceSummary summary)))))
  (CompilerLoadNoSurfaceSummary))

(define (compiler-load-session-state-surface-summary-find-source
  [state : (& state CompilerLoadSessionState)]
  [source-path-id : i64]) : CompilerLoadMaybeSurfaceSummary
  (compiler-load-surface-summary-find-source-in
    (& (compiler-load-session-state-surface-summaries state))
    source-path-id))

(define (compiler-load-surface-summary-find-module-in
  [summaries : (& CompilerLoadSurfaceSummaryList)]
  [module-id : i64]) : CompilerLoadMaybeSurfaceSummary
  (for [index
    (iterator.range 0 (compiler-load-surface-summary-list-count summaries))]
    (let
      [summary : CompilerLoadSurfaceSummary
        (compiler-load-surface-summary-list-at summaries index)]
      (when
        (= summary.module-id module-id)
        (return (CompilerLoadSomeSurfaceSummary summary)))))
  (CompilerLoadNoSurfaceSummary))

(define (compiler-load-session-state-surface-summary-find-module
  [state : (& state CompilerLoadSessionState)]
  [module-id : i64]) : CompilerLoadMaybeSurfaceSummary
  (compiler-load-surface-summary-find-module-in
    (& (compiler-load-session-state-surface-summaries state))
    module-id))

(define (compiler-load-surface-summary-find-module [module-id : i64]) : CompilerLoadMaybeSurfaceSummary
  (compiler-load-session-state-surface-summary-find-module
    (& compiler-load-active-session-state)
    module-id))

(define (compiler-load-session-state-surface-summary-seen-expected-module?
  [state : (& state CompilerLoadSessionState)]
  [source-path-id : i64]
  [expected-module : ast.AstMaybeModuleName]
  [seen : sym_i64_env.SymI64Env]) : bool
  (match (compiler-load-session-state-surface-summary-find-source
    state
    source-path-id)
    [(CompilerLoadNoSurfaceSummary) false]
    [(CompilerLoadSomeSurfaceSummary summary)
      (and
        (match expected-module
          [(Some _)
            ;; A qualified alias requires a concrete declaration module.
            (not
              (=
                summary.declaration-module-id
                cbi.compiler-builtin-id-fix-empty))]
          [(No) summary.qualified-load])
        (compiler-load-seen-module-contains? seen "" summary.module-id))]))

(define (compiler-load-surface-summary-seen-expected-module?
  [source-path-id : i64]
  [expected-module : ast.AstMaybeModuleName]
  [seen : sym_i64_env.SymI64Env]) : bool
  (let
    [bound-6 (compiler-load-active-session-state-shared-view)]
    (compiler-load-session-state-surface-summary-seen-expected-module?
      bound-6
      source-path-id
      expected-module
      seen)))

(define (compiler-load-seen-expected-module-with-paths
  [state : (& CompilerLoadSessionState)]
  [path : String]
  [source-path-id : i64]
  [expected-module : ast.AstMaybeModuleName]
  [adopt-declared-module : bool]
  [seen : sym_i64_env.SymI64Env]) : ResultCompilerLoadWithPaths
  (match (compiler-load-session-state-surface-summary-find-source
    state
    source-path-id)
    [(CompilerLoadNoSurfaceSummary)
      (Ok
        (ast.ast-decl-list-new)
        (ast.ast-decl-path-list-new)
        (ast.ast-decl-module-list-new)
        seen)]
    [(CompilerLoadSomeSurfaceSummary summary)
      (let
        [module-id : i64 summary.module-id]
        (match expected-module
          [(Some expected-id)
            (when
              (and
                (not adopt-declared-module)
                summary.explicit-module
                (not (= module-id expected-id)))
              (return
                (Err
                  (box
                    (cdiag.compiler-diagnostic-load
                      ModuleIdentity
                      (cdiag.compiler-diagnostic-at-start
                        (string.copy path)
                        (str_cat.str-cat
                          "compiler-load: import expected module "
                          (ci.intern-str expected-id)
                          " but loaded "
                          (ci.intern-syntax-name-text-or
                            module-id
                            "<structural-module>"))))))))]
          [(No) unit])
        (if (match expected-module
          [(Some expected-id)
            (or adopt-declared-module (= module-id expected-id))]
          [(No) false])
          (Ok
            (ast.ast-decl-cons
              (& (ast.ast-decl-module-id module-id))
              (& (ast.ast-decl-list-new)))
            (ast.ast-decl-path-list-prepend-builder-with-owner-id
              path
              source-path-id
              (ast.ast-decl-path-list-new))
            (ast.ast-decl-module-cons-id
              module-id
              (& (ast.ast-decl-module-list-new)))
            seen)
          (Ok
            (ast.ast-decl-list-new)
            (ast.ast-decl-path-list-new)
            (ast.ast-decl-module-list-new)
            seen)))]))

(define (compiler-load-generated-import-source-path
  [display-path : String]
  [provenance-id : i64]) : String
  ;; Package emission projects paths for symbol ownership, but generated
  ;; imports still resolve relative to the file that invoked the macro.
  ;; Synthetic provenance tags (`<embedded-stdlib>:...`, `<tli-stdlib>:...`,
  ;; `<generated>`, `tli:...`) never name disk files; fall back to
  ;; `display-path` without probing them on disk.
  (when
    (ci.intern-renderable-id? provenance-id)
    (let
      [path : String (ci.intern-str provenance-id)]
      (when
        (and
          (not (compiler-load-synthetic-provenance-path? (& path)))
          (compiler-load-module-source-on-disk?
            (& compiler-load-active-session-state)
            (& path)))
        (return path))))
  display-path)

(define (compiler-load-resolved-path-id-for-generated-import-with-state
  [state : (& CompilerLoadSessionState)]
  [resolved : String]
  [expected-module : ast.AstMaybeModuleName]) : i64
  (let
    [source-path-id : i64 (compiler-load-source-path-id resolved)]
    (match (compiler-load-session-state-surface-summary-find-source
      state
      source-path-id)
      [(CompilerLoadSomeSurfaceSummary _) (return source-path-id)]
      [(CompilerLoadNoSurfaceSummary) unit]))
  (match expected-module
    [(No) (ci.intern-generated-canonical-name resolved)]
    [(Some module-id)
      (match (compiler-load-session-state-surface-summary-find-module
        state
        module-id)
        [(CompilerLoadNoSurfaceSummary)
          (ci.intern-generated-canonical-name resolved)]
        [(CompilerLoadSomeSurfaceSummary summary)
          ;; Package resolution and summary construction both retain normalized
          ;; spellings. Compare those directly: source-token IDs and generated
          ;; canonical IDs intentionally occupy different identity domains.
          (if (string.eq summary.source-path resolved)
            summary.source-path-id
            (ci.intern-generated-canonical-name resolved))])]))

;; Serial/test compatibility adapter.
(define (compiler-load-surface-summary-remove-source-in
  [summaries : CompilerLoadSurfaceSummaryList]
  [source-path-id : i64]) : CompilerLoadSurfaceSummaryList
  (let
    [len : i64 (compiler-load-surface-summary-list-count summaries)]
    [kept : i64 0]
    (for [physical-index (iterator.range 0 len)]
      (if (not
        (=
          (__tl-project-field
            (array-ref summaries.slots physical-index)
            source-path-id)
          source-path-id))
        (+= kept 1)
        unit))
    (if (= kept len)
      summaries
      (let
        [slots : (__tl_dyn-array CompilerLoadSurfaceSummary)
          (__tl_make-array CompilerLoadSurfaceSummary kept)]
        [write-index : i64 0]
        (for [read-index (iterator.range 0 len)]
          (when
            (not
              (=
                (array-ref summaries.slots read-index).source-path-id
                source-path-id))
            (set!
              (array-ref slots write-index)
              (clone-compiler-load-surface-summary
                (& (array-ref summaries.slots read-index))))
            (+= write-index 1)))
        (CompilerLoadSurfaceSummaryList slots kept)))))

(define (compiler-load-session-state-surface-summary-remove-source!
  [state : (& CompilerLoadSessionState)]
  [source-path-id : i64]) : unit
  (compiler-load-surface-summaries-epoch-bump!)
  (let
    [payload-owner : i64
      (compiler-load-session-state-surface-summary-owner-arena-ensure! state)]
    (in-arena
      (unsafe
        (arena.from-raw-handle payload-owner))
      (owned_view.compiler-owned-cell-set!
        state.surface-summaries
        0
        (compiler-load-surface-summary-remove-source-in
          (compiler-load-session-state-surface-summaries state)
          source-path-id)))))

(define (compiler-load-surface-summary-remove-source! [source-path-id : i64]) : unit
  (compiler-load-session-state-surface-summary-remove-source!
    (& compiler-load-active-session-state)
    source-path-id))

(define (compiler-load-surface-summary-load-with-pools
  [load-state : (& CompilerLoadSessionState)]
  [path : (& str)]
  [parse-identity : CompilerLoadParseIdentity]
  [stdlib-roots : (& svec.Vec)]
  [expected-module : ast.AstMaybeModuleName]
  [import-root : (& str)]
  [cfgs : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]) : unit
  (let
    [parse-cfgs : sym_i64_env.SymI64Env cfgs]
    [source-path-id : i64 parse-identity.source-path-id]
    [fallback-id : i64 parse-identity.module-fallback-id]
    [serve : bool
      (compiler-load-session-state-parsed-programs-serve? load-state true)]
    [consumer : CompilerLoadParsedProgramConsumer
      (compiler-load-parsed-program-reader)]
    (match (if (compiler-load-module-source-on-disk? load-state path)
      (compiler-load-session-state-parse-shared
        load-state
        serve
        true
        CompilerLoadProgramFile
        path
        source-path-id
        (& "")
        parse-cfgs
        pools
        (& consumer)
        stdlib-roots)
      (match (compiler-load-embedded-stdlib-source-for-path
        (& (string.copy path)))
        [(CompilerEmbeddedStdlibSomeSource source)
          (compiler-load-session-state-parse-shared
            load-state
            serve
            true
            CompilerLoadProgramEmbedded
            path
            source-path-id
            (& source)
            parse-cfgs
            pools
            (& consumer)
            stdlib-roots)]
        [(CompilerEmbeddedStdlibNoSource)
          (parser.ResultAstProgramDiagnostic.Err
            (compiler-load-source-read-diagnostic (& path)))]))
      [(Ok program)
        (match (compiler-load-surface-summary-build
          (& (string.copy path))
          source-path-id
          import-root
          (& program)
          fallback-id
          (not (compiler-load-no-expected-module? expected-module)))
          [(Ok summary)
            (compiler-load-session-state-record-surface-summary!
              load-state
              (& summary))]
          [(Err _) unit])]
      [(Err _) unit])))

(define (compiler-load-surface-summary-ensure-with-pools
  [load-state : (& CompilerLoadSessionState)]
  [path : (& str)]
  [source-path-id : i64]
  [stdlib-roots : (& svec.Vec)]
  [expected-module : ast.AstMaybeModuleName]
  [import-root : (& str)]
  [cfgs : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]) : unit
  (let
    [fallback : String (compiler-load-canonical-module-id-from-path path)]
    [parse-identity : CompilerLoadParseIdentity
      (CompilerLoadParseIdentity
        source-path-id
        (compiler-load-module-fallback-id-for-parse
          (& fallback)
          expected-module)
        cbi.compiler-builtin-id-fix-empty)]
    (match (compiler-load-session-state-surface-summary-find-source
      load-state
      parse-identity.source-path-id)
      [(CompilerLoadSomeSurfaceSummary _) unit]
      [(CompilerLoadNoSurfaceSummary)
        (compiler-load-surface-summary-load-with-pools
          load-state
          path
          parse-identity
          stdlib-roots
          expected-module
          import-root
          cfgs
          pools)])))

(define (compiler-load-surface-summary-refresh-with-state-and-pools
  [load-state : (& CompilerLoadSessionState)]
  [path : (& str)]
  [source-path-id : i64]
  [stdlib-roots : (& svec.Vec)]
  [expected-module : ast.AstMaybeModuleName]
  [import-root : (& str)]
  [cfgs : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]) : unit
  (let
    [fallback : String (compiler-load-canonical-module-id-from-path path)]
    [parse-identity : CompilerLoadParseIdentity
      (CompilerLoadParseIdentity
        source-path-id
        (compiler-load-module-fallback-id-for-parse
          (& fallback)
          expected-module)
        cbi.compiler-builtin-id-fix-empty)]
    (compiler-load-session-state-surface-summary-remove-source!
      load-state
      parse-identity.source-path-id)
    (compiler-load-surface-summary-load-with-pools
      load-state
      path
      parse-identity
      stdlib-roots
      expected-module
      import-root
      cfgs
      pools)))

(define (compiler-load-surface-summary-refresh-with-pools
  [path : (& str)]
  [source-path-id : i64]
  [stdlib-roots : (& svec.Vec)]
  [expected-module : ast.AstMaybeModuleName]
  [import-root : (& str)]
  [cfgs : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]) : unit
  ;; Typecheck/package compatibility path; driver-owned loading calls the
  ;; state-taking traversal functions above.
  (compiler-load-surface-summary-refresh-with-state-and-pools
    (& (compiler-load-active-session-state-shared-view))
    path
    source-path-id
    stdlib-roots
    expected-module
    import-root
    cfgs
    pools))

(define (compiler-load-surface-summary-decl-requires-eager?
  [decl : (& CompilerLoadSurfaceDecl)]) : bool
  (or
    (match decl.kind
      [(CompilerLoadSurfaceExtern) true]
      [_ false])
    decl.has-cleanup
    decl.has-export
    decl.has-generated-meta))

(define (compiler-load-surface-summary-decls-require-eager?
  [decls : (& decls CompilerLoadSurfaceDeclList)]) : bool
  (for [index (iterator.range 0 (compiler-load-surface-decl-list-count decls))]
    (when
      (compiler-load-surface-summary-decl-requires-eager?
        (& (compiler-load-surface-decl-list-at decls index)))
      (return true)))
  false)

(define (compiler-load-lazy-alias-demand-none) : CompilerLoadLazyAliasDemand
  (CompilerLoadLazyAliasDemand false false false (sym_i64_env.sym-i64-empty)))

(define (compiler-load-lazy-alias-demand-qualified [member : i64]) : CompilerLoadLazyAliasDemand
  (CompilerLoadLazyAliasDemand
    true
    false
    false
    (sym_i64_env.sym-i64-bind-id (sym_i64_env.sym-i64-empty) member 1)))

(define (compiler-load-lazy-alias-demand-direct) : CompilerLoadLazyAliasDemand
  (CompilerLoadLazyAliasDemand false true false (sym_i64_env.sym-i64-empty)))

(define (compiler-load-lazy-alias-demand-unknown) : CompilerLoadLazyAliasDemand
  (CompilerLoadLazyAliasDemand false false true (sym_i64_env.sym-i64-empty)))

(define (compiler-load-structural-member-set-add-id
  [members : sym_i64_env.SymI64Env]
  [member-id : i64]) : sym_i64_env.SymI64Env
  (if (sym_i64_env.sym-i64-contains-id members member-id)
    members
    (sym_i64_env.sym-i64-bind-id members member-id 1)))

(define (compiler-load-structural-member-set-union-from
  [members : sym_i64_env.SymI64Env]
  [additions : sym_i64_env.SymI64Env]) : sym_i64_env.SymI64Env
  (match (sym_i64_env.sym-i64-view additions)
    [(SymI64ViewNil) members]
    [(SymI64ViewBind member-id _ rest)
      (compiler-load-structural-member-set-add-id
        (compiler-load-structural-member-set-union-from members rest)
        member-id)]))

(define (compiler-load-structural-member-set-union
  [left : sym_i64_env.SymI64Env]
  [right : sym_i64_env.SymI64Env]) : sym_i64_env.SymI64Env
  (match (sym_i64_env.sym-i64-view left)
    [(SymI64ViewNil) right]
    [_
      (match (sym_i64_env.sym-i64-view right)
        [(SymI64ViewNil) left]
        [_ (compiler-load-structural-member-set-union-from left right)])]))

(define (compiler-load-lazy-alias-demand-merge
  [left : CompilerLoadLazyAliasDemand]
  [right : CompilerLoadLazyAliasDemand]) : CompilerLoadLazyAliasDemand
  (CompilerLoadLazyAliasDemand
    (or left.qualified right.qualified)
    (or left.direct right.direct)
    (or left.unknown right.unknown)
    (compiler-load-structural-member-set-union left.members right.members)))

(define (compiler-load-lazy-dotted-tail-after-prefix-id-with-intern-state
  [interns : (& interns ci.InternCompatState)]
  [name : i64]
  [prefix : i64]) : i64
  (if (ci.intern-compat-state-dotted? interns prefix)
    (if (and
      (ci.intern-compat-state-dotted? interns name)
      (=
        (ci.intern-compat-state-leading-dot-id interns name)
        (ci.intern-compat-state-leading-dot-id interns prefix)))
      (compiler-load-lazy-dotted-tail-after-prefix-id-with-intern-state
        interns
        (ci.intern-compat-state-dotted-tail-id interns name)
        (ci.intern-compat-state-dotted-tail-id interns prefix))
      -1)
    (if (and
      (ci.intern-compat-state-dotted? interns name)
      (= (ci.intern-compat-state-leading-dot-id interns name) prefix))
      (ci.intern-compat-state-dotted-tail-id interns name)
      -1)))

(define (compiler-load-session-intern-renderable-id-active?
  [interns : (& interns ci.InternCompatState)]
  [id : i64]) : bool
  (and
    (ci.intern-renderable-id? id)
    (or
      (< id (ci.intern-compat-state-pool-len interns))
      (ci.intern-compat-state-generated-id-active? interns id))))

(define (compiler-load-session-state-lazy-tail-after-prefix-id
  [state : (& CompilerLoadSessionState)]
  [name : i64]
  [alias : i64]) : i64
  (let
    [interns : ci.InternCompatState (compiler-load-session-state-interns state)]
    (unless
      (and
        (compiler-load-session-intern-renderable-id-active? (& interns) name)
        (compiler-load-session-intern-renderable-id-active? (& interns) alias))
      (return -1))
    (if (ci.intern-compat-state-qualified? (& interns) name)
      (if (=
        (ci.intern-compat-state-qualified-module-id (& interns) name)
        alias)
        (ci.intern-compat-state-qualified-base-id (& interns) name)
        -1)
      (compiler-load-lazy-dotted-tail-after-prefix-id-with-intern-state
        (& interns)
        name
        alias))))

(define (compiler-load-session-state-lazy-qualified-observer
  [state : (& state CompilerLoadSessionState)]) : (&
    state
    CompilerLoadLazyQualifiedObserverState)
  (& state.lazy-qualified-observer))

(define (compiler-load-lazy-qualified-observer-flag
  [observer : (& observer CompilerLoadLazyQualifiedObserverState)]
  [index : i64]) : bool
  (array-ref observer.flags index))

(define (compiler-load-lazy-qualified-observer-flag-set!
  [observer : (&mut observer CompilerLoadLazyQualifiedObserverState)]
  [index : i64]
  [value : bool]) : unit
  (set! (array-ref observer.flags index) value))

(define (compiler-load-lazy-qualified-observer-root-id
  [observer : (& observer CompilerLoadLazyQualifiedObserverState)]
  [index : i64]) : i64
  (array-ref observer.root-ids index))

(define (compiler-load-lazy-qualified-observer-root-id-set!
  [observer : (&mut observer CompilerLoadLazyQualifiedObserverState)]
  [index : i64]
  [value : i64]) : unit
  (set! (array-ref observer.root-ids index) value))

(define (compiler-load-lazy-qualified-observer-members
  [observer : (& observer CompilerLoadLazyQualifiedObserverState)]
  [index : i64]) : sym_i64_env.SymI64Env
  (sym_i64_env.sym-i64-shared-view (& (array-ref observer.member-sets index))))

(define (compiler-load-lazy-qualified-observer-members-set!
  [observer : (&mut observer CompilerLoadLazyQualifiedObserverState)]
  [index : i64]
  [value : sym_i64_env.SymI64Env]) : unit
  (set! (array-ref observer.member-sets index) value))

(define (compiler-load-session-state-lazy-qualified-observer-active?
  [state : (& state CompilerLoadSessionState)]) : bool
  (let
    [observer : (& state CompilerLoadLazyQualifiedObserverState)
      (compiler-load-session-state-lazy-qualified-observer state)]
    (compiler-load-lazy-qualified-observer-flag observer 0)))

(define (compiler-load-session-state-lazy-qualified-observer-exhaustive?
  [state : (& state CompilerLoadSessionState)]) : bool
  (let
    [observer : (& state CompilerLoadLazyQualifiedObserverState)
      (compiler-load-session-state-lazy-qualified-observer state)]
    (compiler-load-lazy-qualified-observer-flag observer 1)))

;; Serial/test compatibility adapters. Production demand walks receive their
;; owning session explicitly and must not observe the active selector.
;; Catalog observers only need lexical bindings that shadow either observed
;; root. Avoid allocating a lexical environment spine for every unrelated
;; parameter, binding, and pattern during those full scans while preserving
;; exact treatment of a local alias-name binding.
(define (compiler-load-session-state-lazy-demand-bind-local-exhaustive
  [state : (& state CompilerLoadSessionState)]
  [locals : sym_i64_env.SymI64Env]
  [name : i64]) : sym_i64_env.SymI64Env
  (let
    [observer : (& state CompilerLoadLazyQualifiedObserverState)
      (compiler-load-session-state-lazy-qualified-observer state)]
    (if (or
      (= name (compiler-load-lazy-qualified-observer-root-id observer 0))
      (= name (compiler-load-lazy-qualified-observer-root-id observer 1)))
      (sym_i64_env.sym-i64-bind-id locals name 1)
      locals)))

(define (compiler-load-session-state-lazy-qualified-observer-reset!
  [state : (&mut state CompilerLoadSessionState)]) : unit
  (let
    [observer : (&mut state CompilerLoadLazyQualifiedObserverState)
      (&mut state.lazy-qualified-observer)]
    (compiler-load-lazy-qualified-observer-flag-set! observer 0 false)
    (compiler-load-lazy-qualified-observer-flag-set! observer 1 false)
    (compiler-load-lazy-qualified-observer-root-id-set! observer 0 0)
    (compiler-load-lazy-qualified-observer-members-set!
      observer
      0
      (sym_i64_env.sym-i64-empty))
    (compiler-load-lazy-qualified-observer-root-id-set! observer 1 0)
    (compiler-load-lazy-qualified-observer-members-set!
      observer
      1
      (sym_i64_env.sym-i64-empty))
    (compiler-load-lazy-qualified-observer-flag-set! observer 2 false)
    (compiler-load-lazy-qualified-observer-flag-set! observer 3 false)
    (set!
      (array-ref observer.stack 0)
      (compiler-load-lazy-qualified-observer-stack-empty))))

(define (compiler-load-lazy-qualified-observer-reset!) : unit
  (let
    [state : CompilerLoadSessionState
      (compiler-load-active-session-state-shared-view)]
    (compiler-load-session-state-lazy-qualified-observer-reset! (&mut state))))

(define (compiler-load-lazy-qualified-observer-members-with-note
  [state : (& CompilerLoadSessionState)]
  [name : i64]
  [root-id : i64]
  [members : sym_i64_env.SymI64Env]) : sym_i64_env.SymI64Env
  (let
    [member-id : i64
      (compiler-load-session-state-lazy-qualified-member-id state name root-id)]
    (if (< member-id 0)
      members
      (compiler-load-structural-member-set-add-id members member-id))))

(define (compiler-load-session-state-lazy-qualified-observer-note!
  [state : (&mut state CompilerLoadSessionState)]
  [name : i64]) : unit
  (let
    ;; The new member set is computed from shared reads before the observer
    ;; is borrowed mutably to store it.
    [members : sym_i64_env.SymI64Env
      (compiler-load-lazy-qualified-observer-members-with-note
        (& (compiler-load-session-state-shared-view (& state)))
        name
        (compiler-load-lazy-qualified-observer-root-id
          (& state.lazy-qualified-observer)
          0)
        (compiler-load-lazy-qualified-observer-members
          (& state.lazy-qualified-observer)
          0))]
    (compiler-load-lazy-qualified-observer-members-set!
      (&mut state.lazy-qualified-observer)
      0
      members)))

(define (compiler-load-session-state-lazy-qualified-observer-note-secondary!
  [state : (&mut state CompilerLoadSessionState)]
  [name : i64]
  [locals : sym_i64_env.SymI64Env]) : unit
  (let
    [secondary-root-id : i64
      (compiler-load-lazy-qualified-observer-root-id
        (& state.lazy-qualified-observer)
        1)]
    (if (compiler-load-session-state-lazy-name-qualified-by-id?
      (& (compiler-load-session-state-shared-view (& state)))
      name
      secondary-root-id)
      (let
        [members : sym_i64_env.SymI64Env
          (compiler-load-lazy-qualified-observer-members-with-note
            (& (compiler-load-session-state-shared-view (& state)))
            name
            secondary-root-id
            (compiler-load-lazy-qualified-observer-members
              (& state.lazy-qualified-observer)
              1))]
        (compiler-load-lazy-qualified-observer-flag-set!
          (&mut state.lazy-qualified-observer)
          2
          true)
        (compiler-load-lazy-qualified-observer-members-set!
          (&mut state.lazy-qualified-observer)
          1
          members))
      (if (and
        (not (sym_i64_env.sym-i64-contains-id locals name))
        (= name secondary-root-id))
        (compiler-load-lazy-qualified-observer-flag-set!
          (&mut state.lazy-qualified-observer)
          3
          true)
        unit))))

(define (compiler-load-session-state-lazy-name-qualified-by-id?
  [state : (& CompilerLoadSessionState)]
  [name : i64]
  [alias : i64]) : bool
  (>=
    (compiler-load-session-state-lazy-tail-after-prefix-id state name alias)
    0))

(define (compiler-load-session-state-lazy-qualified-member-id
  [state : (& CompilerLoadSessionState)]
  [name : i64]
  [alias : i64]) : i64
  (let
    [base : i64
      (compiler-load-session-state-lazy-tail-after-prefix-id state name alias)]
    [interns : ci.InternCompatState (compiler-load-session-state-interns state)]
    (if (and
      (ci.intern-renderable-id? base)
      (ci.intern-compat-state-dotted? (& interns) base))
      (ci.intern-compat-state-leading-dot-id (& interns) base)
      base)))

(define (compiler-load-lazy-surface-variant-direct-name?
  [variants : (& ast.AstVariantDefList)]
  [name : i64]) : bool
  (compiler-load-lazy-surface-variant-direct-name-at? variants name))

(define (compiler-load-lazy-surface-variant-direct-name-at?
  [variants : (& variants ast.AstVariantDefList)]
  [name : i64]) : bool
  (for [index (iterator.range 0 (ast.ast-variant-def-list-len variants))]
    (match (ast.ast-variant-def-list-get
      variants
      index
      (ast.ast-variant-def-fallback))
      [(Def variant-name _ _)
        (when (= variant-name name) (return true))
        unit]))
  false)

(define (compiler-load-lazy-surface-decl-direct-name?
  [decl : (& CompilerLoadSurfaceDecl)]
  [name : i64]) : bool
  (or
    (= decl.name name)
    (match (& decl.signature)
      [(CompilerLoadSurfaceEnumSignature _ _ _ variants)
        (compiler-load-lazy-surface-variant-direct-name? (& variants) name)]
      [_ false])))

(define (compiler-load-lazy-surface-decls-direct-name?
  [decls : (& decls CompilerLoadSurfaceDeclList)]
  [name : i64]) : bool
  (for [index (iterator.range 0 (compiler-load-surface-decl-list-count decls))]
    (when
      (compiler-load-lazy-surface-decl-direct-name?
        (& (compiler-load-surface-decl-list-at decls index))
        name)
      (return true)))
  false)

(define (compiler-load-session-state-lazy-name-canonical-qualified?
  [state : (& CompilerLoadSessionState)]
  [name : i64]
  [alias : i64]
  [canonical : i64]) : bool
  (and
    (not (= canonical cbi.compiler-builtin-id-fix-empty))
    (not (= canonical alias))
    (compiler-load-session-state-lazy-name-qualified-by-id?
      state
      name
      canonical)))

(define (compiler-load-session-state-lazy-name-root-id
  [state : (& CompilerLoadSessionState)]
  [name : i64]) : i64
  (let
    [interns : ci.InternCompatState (compiler-load-session-state-interns state)]
    [head : i64
      (if (ci.intern-compat-state-qualified? (& interns) name)
        (ci.intern-compat-state-qualified-module-id (& interns) name)
        name)]
    (if (ci.intern-compat-state-dotted? (& interns) head)
      (ci.intern-compat-state-leading-dot-id (& interns) head)
      head)))

;; `value-context` marks expression and place names. There a dotted name whose
;; leading segment is a local binding is a projection (SPEC 4.4.3), not a
;; canonical module path; type and pattern names are never projections. Any
;; other canonical match is a use. A module-scope binding that shadows the root
;; still loads the otherwise-unused import: SPEC 4.4 loads every import, and
;; 4.4.3 lets an existing fully qualified value win over such a global.
(define (compiler-load-session-state-lazy-name-demand
  [state : (& CompilerLoadSessionState)]
  [name : i64]
  [alias : i64]
  [canonical : i64]
  [summary : (& summary CompilerLoadSurfaceSummary)]
  [locals : sym_i64_env.SymI64Env]
  [value-context : bool]) : CompilerLoadLazyAliasDemand
  (if (compiler-load-session-state-lazy-qualified-observer-active? state)
    (compiler-load-session-state-lazy-qualified-observer-note-secondary!
      (&mut (compiler-load-session-state-shared-view state))
      name
      locals)
    unit)
  (cond
    [(compiler-load-session-state-lazy-name-qualified-by-id? state name alias)
      (let
        [member-id : i64
          (compiler-load-session-state-lazy-qualified-member-id
            state
            name
            alias)]
        (if (< member-id 0)
          (compiler-load-lazy-alias-demand-unknown)
          (begin
            (if (compiler-load-session-state-lazy-qualified-observer-active?
              state)
              (compiler-load-session-state-lazy-qualified-observer-note!
                (&mut (compiler-load-session-state-shared-view state))
                name)
              unit)
            (compiler-load-lazy-alias-demand-qualified member-id))))]
    ;; SPEC 4.4.3 also accepts the imported module's full canonical path, so
    ;; a name under that identity is a use like the alias.
    [(and
        (compiler-load-session-state-lazy-name-canonical-qualified?
          state
          name
          alias
          canonical)
        (not
          (and
            value-context
            (sym_i64_env.sym-i64-contains-id
              locals
              (compiler-load-session-state-lazy-name-root-id state name)))))
      (let
        [member-id : i64
          (compiler-load-session-state-lazy-qualified-member-id
            state
            name
            canonical)]
        (if (< member-id 0)
          (compiler-load-lazy-alias-demand-unknown)
          (compiler-load-lazy-alias-demand-qualified member-id)))]
    [(sym_i64_env.sym-i64-contains-id locals name)
      (compiler-load-lazy-alias-demand-none)]
    [(or
        (= name alias)
        (compiler-load-lazy-surface-decls-direct-name? summary.decls name))
      (compiler-load-lazy-alias-demand-direct)]
    [else (compiler-load-lazy-alias-demand-none)]))

(define (compiler-load-surface-decl-decl-emitting?
  [decl : (& CompilerLoadSurfaceDecl)]) : bool
  (and
    (match decl.kind
      [(CompilerLoadSurfaceMacro) true]
      [_ false])
    (match (& decl.macro-result)
      [(or (CompilerLoadSurfaceMacroModule) (CompilerLoadSurfaceMacroDecls))
        true]
      [_ false])))

(define (compiler-load-surface-decls-decl-emitting-only?
  [decls : (& CompilerLoadSurfaceDeclList)]) : bool
  (let
    [len : i64 (compiler-load-surface-decl-list-count decls)]
    (when (= len 0) (return false))
    (for [index (iterator.range 0 len)]
      (when
        (not
          (compiler-load-surface-decl-decl-emitting?
            (& (compiler-load-surface-decl-list-at decls index))))
        (return false)))
    true))

(define (compiler-load-surface-lazy-policy
  [decls : (& CompilerLoadSurfaceDeclList)]
  [has-tests : bool]
  [has-export-metadata : bool]
  [has-generated-decls : bool]
  [has-decl-emitting-macro : bool]) : CompilerLoadLazyImportPolicy
  (if (or
    has-tests
    has-export-metadata
    has-generated-decls
    (compiler-load-surface-summary-decls-require-eager? decls))
    (CompilerLoadLazyImportEager)
    (if has-decl-emitting-macro
      (if (compiler-load-surface-decls-decl-emitting-only? decls)
        (CompilerLoadLazyImportQualified)
        (CompilerLoadLazyImportEager))
      (CompilerLoadLazyImportDirect))))

(define (compiler-load-lazy-alias-demand-requires-load?
  [policy : CompilerLoadLazyImportPolicy]
  [demand : CompilerLoadLazyAliasDemand]) : bool
  (match policy
    [(CompilerLoadLazyImportEager) true]
    [(CompilerLoadLazyImportQualified) (or demand.qualified demand.unknown)]
    [(CompilerLoadLazyImportDirect)
      (or demand.qualified demand.direct demand.unknown)]))

(define (compiler-load-session-state-lazy-type-id-demand
  [state : (& CompilerLoadSessionState)]
  [type-id : i64]
  [alias : i64]
  [canonical : i64]
  [summary : (& summary CompilerLoadSurfaceSummary)]
  [locals : sym_i64_env.SymI64Env]) : CompilerLoadLazyAliasDemand
  (compiler-load-session-state-lazy-type-demand
    state
    (ast.ty-node-get type-id)
    alias
    canonical
    summary
    locals))

(define (compiler-load-session-state-lazy-type-list-demand
  [state : (& CompilerLoadSessionState)]
  [types : (& ast.AstTypeList)]
  [alias : i64]
  [canonical : i64]
  [summary : (& summary CompilerLoadSurfaceSummary)]
  [locals : sym_i64_env.SymI64Env]) : CompilerLoadLazyAliasDemand
  (ast.ast-type-id-list-fold
    (owned_view.compiler-owned-reference-shared-view types)
    compiler-load-lazy-alias-demand-merge
    (compiler-load-lazy-alias-demand-none)
    compiler-load-lazy-type-id-demand-hook
    state
    alias
    canonical
    summary
    locals))

(define (compiler-load-session-state-lazy-type-demand
  [state : (& CompilerLoadSessionState)]
  [ty : ast.AstType]
  [alias : i64]
  [canonical : i64]
  [summary : (& summary CompilerLoadSurfaceSummary)]
  [locals : sym_i64_env.SymI64Env]) : CompilerLoadLazyAliasDemand
  (match (& ty)
    [(or (Enum name) (EnumArgs name _) (Struct name) (StructArgs name _)
         (Var name) (VarArgs name _))
      (compiler-load-session-state-lazy-name-demand
        state
        name
        alias
        canonical
        summary
        locals
        false)]
    [_
      (ast.ast-type-fold-children
        ty
        (ast.ast-node-pool-reader-type-segment-bases)
        compiler-load-lazy-alias-demand-merge
        (compiler-load-lazy-alias-demand-none)
        compiler-load-lazy-type-id-demand-hook
        state
        alias
        canonical
        summary
        locals)]))

(define (compiler-load-session-state-lazy-maybe-type-demand
  [state : (& CompilerLoadSessionState)]
  [maybe-ty : (& ast.AstMaybeType)]
  [alias : i64]
  [canonical : i64]
  [summary : (& summary CompilerLoadSurfaceSummary)]
  [locals : sym_i64_env.SymI64Env]) : CompilerLoadLazyAliasDemand
  (match (deref maybe-ty)
    [(No) (compiler-load-lazy-alias-demand-none)]
    [(Some ty)
      (compiler-load-session-state-lazy-type-demand
        state
        ty
        alias
        canonical
        summary
        locals)]))

(define (compiler-load-session-state-lazy-param-list-demand-at?
  [state : (& CompilerLoadSessionState)]
  [params : (& params ast.AstParamList)]
  [alias : i64]
  [canonical : i64]
  [summary : (& summary CompilerLoadSurfaceSummary)]
  [locals : sym_i64_env.SymI64Env]
  [index : i64]) : CompilerLoadLazyAliasDemand
  (if (>= index (ast.ast-param-list-len params))
    (compiler-load-lazy-alias-demand-none)
    (match (ast.ast-param-list-get params index (ast.ast-param-fallback))
      [(Param _ ty _)
        (compiler-load-lazy-alias-demand-merge
          (compiler-load-session-state-lazy-type-demand
            state
            ty
            alias
            canonical
            summary
            locals)
          (compiler-load-session-state-lazy-param-list-demand-at?
            state
            params
            alias
            canonical
            summary
            locals
            (+ index 1)))])))

(define (compiler-load-session-state-lazy-param-list-demand
  [state : (& CompilerLoadSessionState)]
  [params : (& params ast.AstParamList)]
  [alias : i64]
  [canonical : i64]
  [summary : (& summary CompilerLoadSurfaceSummary)]
  [locals : sym_i64_env.SymI64Env]) : CompilerLoadLazyAliasDemand
  (compiler-load-session-state-lazy-param-list-demand-at?
    state
    (& params)
    alias
    canonical
    summary
    locals
    0))

(define (compiler-load-session-state-lazy-param-list-locals-at
  [state : (& state CompilerLoadSessionState)]
  [params : (& params ast.AstParamList)]
  [locals : sym_i64_env.SymI64Env]
  [index : i64]) : sym_i64_env.SymI64Env
  (if (>= index (ast.ast-param-list-len params))
    locals
    (match (ast.ast-param-list-get params index (ast.ast-param-fallback))
      [(Param name _ _)
        (compiler-load-session-state-lazy-param-list-locals-at
          state
          params
          (if (compiler-load-session-state-lazy-qualified-observer-exhaustive?
            state)
            (compiler-load-session-state-lazy-demand-bind-local-exhaustive
              state
              locals
              name)
            (sym_i64_env.sym-i64-bind-id locals name 1))
          (+ index 1))])))

(define (compiler-load-session-state-lazy-param-list-locals
  [state : (& CompilerLoadSessionState)]
  [params : (& ast.AstParamList)]
  [locals : sym_i64_env.SymI64Env]) : sym_i64_env.SymI64Env
  (compiler-load-session-state-lazy-param-list-locals-at state params locals 0))

;; Module-macro catalog selection shares this structural walker with lazy
;; imports. Keep declaration signatures and generated metadata visible here so
;; an unrelated struct/macro elsewhere in the importer does not become an
;; artificial `unknown` demand for every alias.
(define (compiler-load-session-state-lazy-macro-param-list-demand-at?
  [state : (& CompilerLoadSessionState)]
  [params : (& params ast.AstMacroParamList)]
  [alias : i64]
  [canonical : i64]
  [summary : (& summary CompilerLoadSurfaceSummary)]
  [locals : sym_i64_env.SymI64Env]
  [index : i64]) : CompilerLoadLazyAliasDemand
  (if (>= index (ast.ast-macro-param-list-len params))
    (compiler-load-lazy-alias-demand-none)
    (match (ast.ast-macro-param-list-get
      params
      index
      (ast.ast-macro-param-fallback))
      [(Param _ ty _ _)
        (compiler-load-lazy-alias-demand-merge
          (compiler-load-session-state-lazy-type-demand
            state
            ty
            alias
            canonical
            summary
            locals)
          (compiler-load-session-state-lazy-macro-param-list-demand-at?
            state
            params
            alias
            canonical
            summary
            locals
            (+ index 1)))])))

(define (compiler-load-session-state-lazy-macro-param-list-demand
  [state : (& CompilerLoadSessionState)]
  [params : (& params ast.AstMacroParamList)]
  [alias : i64]
  [canonical : i64]
  [summary : (& summary CompilerLoadSurfaceSummary)]
  [locals : sym_i64_env.SymI64Env]) : CompilerLoadLazyAliasDemand
  (compiler-load-session-state-lazy-macro-param-list-demand-at?
    state
    (& params)
    alias
    canonical
    summary
    locals
    0))

(define (compiler-load-session-state-lazy-macro-param-list-locals-at
  [state : (& state CompilerLoadSessionState)]
  [params : (& params ast.AstMacroParamList)]
  [locals : sym_i64_env.SymI64Env]
  [index : i64]) : sym_i64_env.SymI64Env
  (if (>= index (ast.ast-macro-param-list-len params))
    locals
    (match (ast.ast-macro-param-list-get
      params
      index
      (ast.ast-macro-param-fallback))
      [(Param name _ _ _)
        (compiler-load-session-state-lazy-macro-param-list-locals-at
          state
          params
          (if (compiler-load-session-state-lazy-qualified-observer-exhaustive?
            state)
            (compiler-load-session-state-lazy-demand-bind-local-exhaustive
              state
              locals
              name)
            (sym_i64_env.sym-i64-bind-id locals name 1))
          (+ index 1))])))

(define (compiler-load-session-state-lazy-macro-param-list-locals
  [state : (& CompilerLoadSessionState)]
  [params : (& ast.AstMacroParamList)]
  [locals : sym_i64_env.SymI64Env]) : sym_i64_env.SymI64Env
  (compiler-load-session-state-lazy-macro-param-list-locals-at
    state
    params
    locals
    0))

(define (compiler-load-session-state-lazy-field-list-demand-at?
  [state : (& CompilerLoadSessionState)]
  [fields : (& fields ast.AstFieldDefList)]
  [alias : i64]
  [canonical : i64]
  [summary : (& summary CompilerLoadSurfaceSummary)]
  [locals : sym_i64_env.SymI64Env]
  [index : i64]) : CompilerLoadLazyAliasDemand
  (if (>= index (ast.ast-field-def-list-len fields))
    (compiler-load-lazy-alias-demand-none)
    (match (ast.ast-field-def-list-get
      fields
      index
      (ast.ast-field-def-fallback))
      [(Def _ ty _ _)
        (compiler-load-lazy-alias-demand-merge
          (compiler-load-session-state-lazy-type-demand
            state
            ty
            alias
            canonical
            summary
            locals)
          (compiler-load-session-state-lazy-field-list-demand-at?
            state
            fields
            alias
            canonical
            summary
            locals
            (+ index 1)))])))

(define (compiler-load-session-state-lazy-field-list-demand
  [state : (& CompilerLoadSessionState)]
  [fields : (& ast.AstFieldDefList)]
  [alias : i64]
  [canonical : i64]
  [summary : (& summary CompilerLoadSurfaceSummary)]
  [locals : sym_i64_env.SymI64Env]) : CompilerLoadLazyAliasDemand
  (compiler-load-session-state-lazy-field-list-demand-at?
    state
    fields
    alias
    canonical
    summary
    locals
    0))

(define (compiler-load-session-state-lazy-variant-list-demand-at?
  [state : (& CompilerLoadSessionState)]
  [variants : (& variants ast.AstVariantDefList)]
  [alias : i64]
  [canonical : i64]
  [summary : (& summary CompilerLoadSurfaceSummary)]
  [locals : sym_i64_env.SymI64Env]
  [index : i64]) : CompilerLoadLazyAliasDemand
  (if (>= index (ast.ast-variant-def-list-len variants))
    (compiler-load-lazy-alias-demand-none)
    (match (ast.ast-variant-def-list-get
      variants
      index
      (ast.ast-variant-def-fallback))
      [(Def _ types _)
        (compiler-load-lazy-alias-demand-merge
          (compiler-load-session-state-lazy-type-list-demand
            state
            (& types)
            alias
            canonical
            summary
            locals)
          (compiler-load-session-state-lazy-variant-list-demand-at?
            state
            variants
            alias
            canonical
            summary
            locals
            (+ index 1)))])))

(define (compiler-load-session-state-lazy-variant-list-demand
  [state : (& CompilerLoadSessionState)]
  [variants : (& ast.AstVariantDefList)]
  [alias : i64]
  [canonical : i64]
  [summary : (& summary CompilerLoadSurfaceSummary)]
  [locals : sym_i64_env.SymI64Env]) : CompilerLoadLazyAliasDemand
  (compiler-load-session-state-lazy-variant-list-demand-at?
    state
    variants
    alias
    canonical
    summary
    locals
    0))

(define (compiler-load-session-state-lazy-pattern-demand
  [state : (& CompilerLoadSessionState)]
  [pattern : ast.AstPattern]
  [alias : i64]
  [canonical : i64]
  [summary : (& summary CompilerLoadSurfaceSummary)]
  [locals : sym_i64_env.SymI64Env]) : CompilerLoadLazyAliasDemand
  (match pattern
    [(Var _ maybe-ty)
      (compiler-load-session-state-lazy-maybe-type-demand
        state
        (& maybe-ty)
        alias
        canonical
        summary
        locals)]
    [(or (Tuple patterns) (Array patterns) (Slice patterns _) (Or patterns)
         (Fields patterns) (Field _ patterns))
      (compiler-load-session-state-lazy-pattern-list-demand
        state
        (& (deref patterns))
        alias
        canonical
        summary
        locals)]
    [(Variant name patterns)
      (compiler-load-lazy-alias-demand-merge
        (compiler-load-session-state-lazy-name-demand
          state
          name
          alias
          canonical
          summary
          locals
          false)
        (compiler-load-session-state-lazy-pattern-list-demand
          state
          (& (deref patterns))
          alias
          canonical
          summary
          locals))]
    [(or (Wildcard) (Binding _) (Literal _))
      (compiler-load-lazy-alias-demand-none)]))

(define (compiler-load-session-state-lazy-pattern-list-demand-at?
  [state : (& CompilerLoadSessionState)]
  [patterns : (& patterns ast.AstPatternList)]
  [alias : i64]
  [canonical : i64]
  [summary : (& summary CompilerLoadSurfaceSummary)]
  [locals : sym_i64_env.SymI64Env]
  [index : i64]) : CompilerLoadLazyAliasDemand
  (if (>= index patterns.len)
    (compiler-load-lazy-alias-demand-none)
    (compiler-load-lazy-alias-demand-merge
      (compiler-load-session-state-lazy-pattern-demand
        state
        (ast.ast-pattern-list-get patterns index (ast.ast-pattern-fallback))
        alias
        canonical
        summary
        locals)
      (compiler-load-session-state-lazy-pattern-list-demand-at?
        state
        patterns
        alias
        canonical
        summary
        locals
        (+ index 1)))))

(define (compiler-load-session-state-lazy-pattern-list-demand
  [state : (& CompilerLoadSessionState)]
  [patterns : (& ast.AstPatternList)]
  [alias : i64]
  [canonical : i64]
  [summary : (& summary CompilerLoadSurfaceSummary)]
  [locals : sym_i64_env.SymI64Env]) : CompilerLoadLazyAliasDemand
  (compiler-load-session-state-lazy-pattern-list-demand-at?
    state
    patterns
    alias
    canonical
    summary
    locals
    0))

(define (compiler-load-session-state-lazy-pattern-locals
  [state : (& state CompilerLoadSessionState)]
  [pattern : (& ast.AstPattern)]
  [locals : sym_i64_env.SymI64Env]) : sym_i64_env.SymI64Env
  (match pattern
    [(or (Var name _) (Binding name))
      (if (compiler-load-session-state-lazy-qualified-observer-exhaustive?
        state)
        (compiler-load-session-state-lazy-demand-bind-local-exhaustive
          state
          locals
          name)
        (sym_i64_env.sym-i64-bind-id locals name 1))]
    [(or (Tuple patterns) (Array patterns) (Slice patterns _) (Or patterns)
         (Fields patterns) (Field _ patterns) (Variant _ patterns))
      (compiler-load-session-state-lazy-pattern-list-locals
        state
        (& (deref patterns))
        locals)]
    [(or (Wildcard) (Literal _)) locals]))

(define (compiler-load-session-state-lazy-pattern-list-locals-at
  [state : (& state CompilerLoadSessionState)]
  [patterns : (& patterns ast.AstPatternList)]
  [locals : sym_i64_env.SymI64Env]
  [index : i64]) : sym_i64_env.SymI64Env
  (if (>= index patterns.len)
    locals
    (compiler-load-session-state-lazy-pattern-list-locals-at
      state
      patterns
      (compiler-load-session-state-lazy-pattern-locals
        state
        (& (ast.ast-pattern-list-get patterns index (ast.ast-pattern-fallback)))
        locals)
      (+ index 1))))

(define (compiler-load-session-state-lazy-pattern-list-locals
  [state : (& state CompilerLoadSessionState)]
  [patterns : (& ast.AstPatternList)]
  [locals : sym_i64_env.SymI64Env]) : sym_i64_env.SymI64Env
  (compiler-load-session-state-lazy-pattern-list-locals-at
    state
    patterns
    locals
    0))

(define (compiler-load-session-state-lazy-expr-list-demand
  [state : (& CompilerLoadSessionState)]
  [exprs : (& ast.AstExprList)]
  [alias : i64]
  [canonical : i64]
  [summary : (& summary CompilerLoadSurfaceSummary)]
  [locals : sym_i64_env.SymI64Env]) : CompilerLoadLazyAliasDemand
  (ast.ast-expr-list-fold
    (owned_view.compiler-owned-reference-shared-view exprs)
    compiler-load-lazy-alias-demand-merge
    (compiler-load-lazy-alias-demand-none)
    compiler-load-lazy-expr-demand-hook
    state
    alias
    canonical
    summary
    locals))

(define (compiler-load-session-state-lazy-let-bindings-demand-at?
  [state : (& CompilerLoadSessionState)]
  [bindings : (& bindings ast.AstLetBindingList)]
  [alias : i64]
  [canonical : i64]
  [summary : (& summary CompilerLoadSurfaceSummary)]
  [locals : sym_i64_env.SymI64Env]
  [index : i64]) : CompilerLoadLazyAliasDemand
  (if (>= index (ast.ast-let-binding-list-len bindings))
    (compiler-load-lazy-alias-demand-none)
    (match (ast.ast-let-binding-list-get
      bindings
      index
      (ast.ast-let-binding-fallback))
      [(Binding name maybe-ty init)
        (compiler-load-lazy-alias-demand-merge
          (compiler-load-session-state-lazy-maybe-type-demand
            state
            (& maybe-ty)
            alias
            canonical
            summary
            locals)
          (compiler-load-lazy-alias-demand-merge
            (compiler-load-session-state-lazy-expr-demand
              state
              init
              alias
              canonical
              summary
              locals)
            (compiler-load-session-state-lazy-let-bindings-demand-at?
              state
              bindings
              alias
              canonical
              summary
              (if (compiler-load-session-state-lazy-qualified-observer-exhaustive?
                state)
                (compiler-load-session-state-lazy-demand-bind-local-exhaustive
                  state
                  locals
                  name)
                (sym_i64_env.sym-i64-bind-id locals name 1))
              (+ index 1))))])))

(define (compiler-load-session-state-lazy-let-bindings-locals-at
  [state : (& state CompilerLoadSessionState)]
  [bindings : (& bindings ast.AstLetBindingList)]
  [locals : sym_i64_env.SymI64Env]
  [index : i64]) : sym_i64_env.SymI64Env
  (if (>= index (ast.ast-let-binding-list-len bindings))
    locals
    (match (ast.ast-let-binding-list-get
      bindings
      index
      (ast.ast-let-binding-fallback))
      [(Binding name _ _)
        (compiler-load-session-state-lazy-let-bindings-locals-at
          state
          bindings
          (if (compiler-load-session-state-lazy-qualified-observer-exhaustive?
            state)
            (compiler-load-session-state-lazy-demand-bind-local-exhaustive
              state
              locals
              name)
            (sym_i64_env.sym-i64-bind-id locals name 1))
          (+ index 1))])))

(define (compiler-load-session-state-lazy-match-arms-demand-at?
  [state : (& CompilerLoadSessionState)]
  [arms : (& arms ast.AstMatchArmList)]
  [alias : i64]
  [canonical : i64]
  [summary : (& summary CompilerLoadSurfaceSummary)]
  [locals : sym_i64_env.SymI64Env]
  [index : i64]) : CompilerLoadLazyAliasDemand
  (if (>= index (ast.ast-match-arm-list-len arms))
    (compiler-load-lazy-alias-demand-none)
    (match (ast.ast-match-arm-list-get arms index (ast.ast-match-arm-fallback))
      [(Arm pattern body)
        (compiler-load-lazy-alias-demand-merge
          (compiler-load-session-state-lazy-pattern-demand
            state
            (ast.clone-ast-pattern (& pattern))
            alias
            canonical
            summary
            locals)
          (compiler-load-lazy-alias-demand-merge
            (compiler-load-session-state-lazy-expr-demand
              state
              body
              alias
              canonical
              summary
              (compiler-load-session-state-lazy-pattern-locals
                state
                (& pattern)
                locals))
            (compiler-load-session-state-lazy-match-arms-demand-at?
              state
              arms
              alias
              canonical
              summary
              locals
              (+ index 1))))])))

(define (compiler-load-session-state-lazy-match-arms-demand
  [state : (& CompilerLoadSessionState)]
  [arms : (& ast.AstMatchArmList)]
  [alias : i64]
  [canonical : i64]
  [summary : (& summary CompilerLoadSurfaceSummary)]
  [locals : sym_i64_env.SymI64Env]) : CompilerLoadLazyAliasDemand
  (compiler-load-session-state-lazy-match-arms-demand-at?
    state
    arms
    alias
    canonical
    summary
    locals
    0))

;; AstExpr child schema hooks take the walk's contexts first and the child last.
(defmacro (compiler-load-lazy-expr-demand-hook
  [state : Expr]
  [alias : Expr]
  [canonical : Expr]
  [summary : Expr]
  [locals : Expr]
  [node-id : Expr]) : Expr
  `(compiler-load-session-state-lazy-expr-demand
    ,state
    ,node-id
    ,alias
    ,canonical
    ,summary
    ,locals))

(defmacro (compiler-load-lazy-type-id-demand-hook
  [state : Expr]
  [alias : Expr]
  [canonical : Expr]
  [summary : Expr]
  [locals : Expr]
  [type-id : Expr]) : Expr
  `(compiler-load-session-state-lazy-type-id-demand
    ,state
    ,type-id
    ,alias
    ,canonical
    ,summary
    ,locals))

(defmacro (compiler-load-lazy-type-demand-hook
  [state : Expr]
  [alias : Expr]
  [canonical : Expr]
  [summary : Expr]
  [locals : Expr]
  [ty : Expr]) : Expr
  `(compiler-load-session-state-lazy-type-demand
    ,state
    ,ty
    ,alias
    ,canonical
    ,summary
    ,locals))

(defmacro (compiler-load-lazy-pattern-demand-hook
  [state : Expr]
  [alias : Expr]
  [canonical : Expr]
  [summary : Expr]
  [locals : Expr]
  [pattern : Expr]) : Expr
  `(compiler-load-session-state-lazy-pattern-demand
    ,state
    ,pattern
    ,alias
    ,canonical
    ,summary
    ,locals))

(define (compiler-load-session-state-lazy-expr-demand
  [state : (& CompilerLoadSessionState)]
  [node-id : i64]
  [alias : i64]
  [canonical : i64]
  [summary : (& summary CompilerLoadSurfaceSummary)]
  [locals : sym_i64_env.SymI64Env]) : CompilerLoadLazyAliasDemand
  ;; Names, binders and quoted syntax are resolved here; the other ordinary
  ;; forms merge their children's demand through the AstExpr child schema.
  (match (ast.ast-node-get node-id)
    [(Var name)
      (compiler-load-session-state-lazy-name-demand
        state
        name
        alias
        canonical
        summary
        locals
        true)]
    [(Let let-box)
      (match (__tl-box-place let-box)
        [(Let bindings body)
          (compiler-load-lazy-alias-demand-merge
            (compiler-load-session-state-lazy-let-bindings-demand-at?
              state
              (& bindings)
              alias
              canonical
              summary
              locals
              0)
            (compiler-load-session-state-lazy-expr-demand
              state
              body
              alias
              canonical
              summary
              (compiler-load-session-state-lazy-let-bindings-locals-at
                state
                (& bindings)
                locals
                0)))])]
    [(Lambda lambda-box)
      (match (__tl-box-place lambda-box)
        [(Lambda params ret body)
          (compiler-load-lazy-alias-demand-merge
            (compiler-load-session-state-lazy-param-list-demand
              state
              params
              alias
              canonical
              summary
              locals)
            (compiler-load-lazy-alias-demand-merge
              (compiler-load-session-state-lazy-maybe-type-demand
                state
                (& ret)
                alias
                canonical
                summary
                locals)
              (compiler-load-session-state-lazy-expr-demand
                state
                body
                alias
                canonical
                summary
                (compiler-load-session-state-lazy-param-list-locals
                  state
                  (& params)
                  locals))))])]
    [(Set target value)
      (compiler-load-lazy-alias-demand-merge
        (compiler-load-session-state-lazy-name-demand
          state
          target
          alias
          canonical
          summary
          locals
          true)
        (compiler-load-session-state-lazy-expr-demand
          state
          value
          alias
          canonical
          summary
          locals))]
    [(Match match-box)
      (match (__tl-box-place match-box)
        [(Match scrutinee arms)
          (compiler-load-lazy-alias-demand-merge
            (compiler-load-session-state-lazy-expr-demand
              state
              scrutinee
              alias
              canonical
              summary
              locals)
            (compiler-load-session-state-lazy-match-arms-demand
              state
              (& arms)
              alias
              canonical
              summary
              locals))])]
    [(Foreach foreach-box)
      (match (__tl-box-place foreach-box)
        [(Foreach index ty start end body)
          (compiler-load-lazy-alias-demand-merge
            (compiler-load-session-state-lazy-type-demand
              state
              ty
              alias
              canonical
              summary
              locals)
            (compiler-load-lazy-alias-demand-merge
              (compiler-load-session-state-lazy-expr-demand
                state
                start
                alias
                canonical
                summary
                locals)
              (compiler-load-lazy-alias-demand-merge
                (compiler-load-session-state-lazy-expr-demand
                  state
                  end
                  alias
                  canonical
                  summary
                  locals)
                (compiler-load-session-state-lazy-expr-demand
                  state
                  body
                  alias
                  canonical
                  summary
                  (if (compiler-load-session-state-lazy-qualified-observer-exhaustive?
                    state)
                    (compiler-load-session-state-lazy-demand-bind-local-exhaustive
                      state
                      locals
                      index)
                    (sym_i64_env.sym-i64-bind-id locals index 1))))))]
        [(Foreach2
            outer
            outer-ty
            outer-start
            outer-end
            inner
            inner-ty
            inner-start
            inner-end
            body)
          (let
            [outer-locals : sym_i64_env.SymI64Env
              (if (compiler-load-session-state-lazy-qualified-observer-exhaustive?
                state)
                (compiler-load-session-state-lazy-demand-bind-local-exhaustive
                  state
                  locals
                  outer)
                (sym_i64_env.sym-i64-bind-id locals outer 1))]
            [body-locals : sym_i64_env.SymI64Env
              (if (compiler-load-session-state-lazy-qualified-observer-exhaustive?
                state)
                (compiler-load-session-state-lazy-demand-bind-local-exhaustive
                  state
                  outer-locals
                  inner)
                (sym_i64_env.sym-i64-bind-id outer-locals inner 1))]
            (compiler-load-lazy-alias-demand-merge
              (compiler-load-session-state-lazy-type-demand
                state
                outer-ty
                alias
                canonical
                summary
                locals)
              (compiler-load-lazy-alias-demand-merge
                (compiler-load-session-state-lazy-type-demand
                  state
                  inner-ty
                  alias
                  canonical
                  summary
                  locals)
                (compiler-load-lazy-alias-demand-merge
                  (compiler-load-session-state-lazy-expr-demand
                    state
                    outer-start
                    alias
                    canonical
                    summary
                    locals)
                  (compiler-load-lazy-alias-demand-merge
                    (compiler-load-session-state-lazy-expr-demand
                      state
                      outer-end
                      alias
                      canonical
                      summary
                      locals)
                    (compiler-load-lazy-alias-demand-merge
                      (compiler-load-session-state-lazy-expr-demand
                        state
                        inner-start
                        alias
                        canonical
                        summary
                        locals)
                      (compiler-load-lazy-alias-demand-merge
                        (compiler-load-session-state-lazy-expr-demand
                          state
                          inner-end
                          alias
                          canonical
                          summary
                          locals)
                        (compiler-load-session-state-lazy-expr-demand
                          state
                          body
                          alias
                          canonical
                          summary
                          body-locals))))))))])]
    [(ForeachActive lane body)
      (compiler-load-session-state-lazy-expr-demand
        state
        body
        alias
        canonical
        summary
        (if (compiler-load-session-state-lazy-qualified-observer-exhaustive?
          state)
          (compiler-load-session-state-lazy-demand-bind-local-exhaustive
            state
            locals
            lane)
          (sym_i64_env.sym-i64-bind-id locals lane 1)))]
    [(SpmdReduce reduce-box)
      (match (__tl-box-place reduce-box)
        [(Reduce _ index ty start end init value)
          (compiler-load-lazy-alias-demand-merge
            (compiler-load-session-state-lazy-type-demand
              state
              ty
              alias
              canonical
              summary
              locals)
            (compiler-load-lazy-alias-demand-merge
              (compiler-load-session-state-lazy-expr-demand
                state
                start
                alias
                canonical
                summary
                locals)
              (compiler-load-lazy-alias-demand-merge
                (compiler-load-session-state-lazy-expr-demand
                  state
                  end
                  alias
                  canonical
                  summary
                  locals)
                (compiler-load-lazy-alias-demand-merge
                  (compiler-load-session-state-lazy-expr-demand
                    state
                    init
                    alias
                    canonical
                    summary
                    locals)
                  (compiler-load-session-state-lazy-expr-demand
                    state
                    value
                    alias
                    canonical
                    summary
                    (if (compiler-load-session-state-lazy-qualified-observer-exhaustive?
                      state)
                      (compiler-load-session-state-lazy-demand-bind-local-exhaustive
                        state
                        locals
                        index)
                      (sym_i64_env.sym-i64-bind-id locals index 1)))))))])]
    [(SpmdScan scan-box)
      (match (__tl-box-place scan-box)
        [(Scan _ index ty start end prefix prefix-ty init value body)
          (let
            ;; The prefix binding's declared type is a type position too.
            [prefix-type : ast.AstMaybeType (ast.AstMaybeType.Some prefix-ty)]
            [value-locals : sym_i64_env.SymI64Env
              (if (compiler-load-session-state-lazy-qualified-observer-exhaustive?
                state)
                (compiler-load-session-state-lazy-demand-bind-local-exhaustive
                  state
                  locals
                  index)
                (sym_i64_env.sym-i64-bind-id locals index 1))]
            [body-locals : sym_i64_env.SymI64Env
              (if (compiler-load-session-state-lazy-qualified-observer-exhaustive?
                state)
                (compiler-load-session-state-lazy-demand-bind-local-exhaustive
                  state
                  value-locals
                  prefix)
                (sym_i64_env.sym-i64-bind-id value-locals prefix 1))]
            (compiler-load-lazy-alias-demand-merge
              (compiler-load-lazy-alias-demand-merge
                (compiler-load-session-state-lazy-type-demand
                  state
                  ty
                  alias
                  canonical
                  summary
                  locals)
                (compiler-load-session-state-lazy-maybe-type-demand
                  state
                  (& prefix-type)
                  alias
                  canonical
                  summary
                  locals))
              (compiler-load-lazy-alias-demand-merge
                (compiler-load-session-state-lazy-expr-demand
                  state
                  start
                  alias
                  canonical
                  summary
                  locals)
                (compiler-load-lazy-alias-demand-merge
                  (compiler-load-session-state-lazy-expr-demand
                    state
                    end
                    alias
                    canonical
                    summary
                    locals)
                  (compiler-load-lazy-alias-demand-merge
                    (compiler-load-session-state-lazy-expr-demand
                      state
                      init
                      alias
                      canonical
                      summary
                      locals)
                    (compiler-load-lazy-alias-demand-merge
                      (compiler-load-session-state-lazy-expr-demand
                        state
                        value
                        alias
                        canonical
                        summary
                        value-locals)
                      (compiler-load-session-state-lazy-expr-demand
                        state
                        body
                        alias
                        canonical
                        summary
                        body-locals)))))))])]
    [(SpmdCompact compact-box)
      (match (__tl-box-place compact-box)
        [(Compact index index-ty start end slot slot-ty init keep body)
          (let
            [keep-locals : sym_i64_env.SymI64Env
              (if (compiler-load-session-state-lazy-qualified-observer-exhaustive?
                state)
                (compiler-load-session-state-lazy-demand-bind-local-exhaustive
                  state
                  locals
                  index)
                (sym_i64_env.sym-i64-bind-id locals index 1))]
            [body-locals : sym_i64_env.SymI64Env
              (if (compiler-load-session-state-lazy-qualified-observer-exhaustive?
                state)
                (compiler-load-session-state-lazy-demand-bind-local-exhaustive
                  state
                  keep-locals
                  slot)
                (sym_i64_env.sym-i64-bind-id keep-locals slot 1))]
            (compiler-load-lazy-alias-demand-merge
              (compiler-load-session-state-lazy-type-demand
                state
                index-ty
                alias
                canonical
                summary
                locals)
              (compiler-load-lazy-alias-demand-merge
                (compiler-load-session-state-lazy-type-demand
                  state
                  slot-ty
                  alias
                  canonical
                  summary
                  locals)
                (compiler-load-lazy-alias-demand-merge
                  (compiler-load-session-state-lazy-expr-demand
                    state
                    start
                    alias
                    canonical
                    summary
                    locals)
                  (compiler-load-lazy-alias-demand-merge
                    (compiler-load-session-state-lazy-expr-demand
                      state
                      end
                      alias
                      canonical
                      summary
                      locals)
                    (compiler-load-lazy-alias-demand-merge
                      (compiler-load-session-state-lazy-expr-demand
                        state
                        init
                        alias
                        canonical
                        summary
                        locals)
                      (compiler-load-lazy-alias-demand-merge
                        (compiler-load-session-state-lazy-expr-demand
                          state
                          keep
                          alias
                          canonical
                          summary
                          keep-locals)
                        (compiler-load-session-state-lazy-expr-demand
                          state
                          body
                          alias
                          canonical
                          summary
                          body-locals))))))))])]
    [(or (Comptime inner) (Quote inner) (Quasiquote inner) (Unquote inner)
         (UnquoteSplicing inner))
      (if (compiler-load-session-state-lazy-qualified-observer-exhaustive?
        state)
        (compiler-load-session-state-lazy-expr-demand
          state
          inner
          alias
          canonical
          summary
          locals)
        (compiler-load-lazy-alias-demand-unknown))]
    ;; Macro-generated and uncommon AST shapes are an explicit eager fence.
    [(or (MacroExpansion _ _ _) (ArrayTake _ _ _) (WithRegion _ _)
         (WithResource _) (BracketClause _) (PtrAddrOf _) (PtrRead _)
         (PtrWrite _ _) (PtrOffset _ _) (PtrCast _ _) (PtrToInt _)
         (IntToPtr _ _) (StringData _) (StringFromBytes _ _) (ArrayData _)
         (CpuIdEax _ _) (CpuIdEbx _ _) (CpuIdEcx _ _) (CpuIdEdx _ _) (Xgetbv _)
         (Syscall _) (ForOwnedState _) (ForOwnedStep _))
      (compiler-load-lazy-alias-demand-unknown)]
    [_
      (ast.ast-expr-fold-children
        (ast.ast-node-get node-id)
        compiler-load-lazy-alias-demand-merge
        (compiler-load-lazy-alias-demand-none)
        compiler-load-lazy-expr-demand-hook
        compiler-load-lazy-type-id-demand-hook
        compiler-load-lazy-type-demand-hook
        compiler-load-lazy-pattern-demand-hook
        state
        alias
        canonical
        summary
        locals)]))

(define (compiler-load-session-state-lazy-module-macro-demand
  [state : (& CompilerLoadSessionState)]
  [call-id : i64]
  [alias : i64]
  [canonical : i64]
  [summary : (& summary CompilerLoadSurfaceSummary)]
  [locals : sym_i64_env.SymI64Env]) : CompilerLoadLazyAliasDemand
  ;; A module macro can introduce declarations that are not visible in the
  ;; static surface. If its direct macro name belongs to this import (through
  ;; either its local alias or canonical module ID), retain the source module
  ;; instead of assuming a later typechecker fast path can materialize it.
  ;; This keeps arbitrary generated-module macros correct.
  (let
    [spanned : i64 (ast.ast-expr-span-wrapper-inner call-id)]
    (if (>= spanned 0)
      (compiler-load-session-state-lazy-module-macro-demand
        state
        spanned
        alias
        canonical
        summary
        locals)
      (match (ast.ast-node-get call-id)
        [(Call func args)
          (let
            [function-demand : CompilerLoadLazyAliasDemand
              (compiler-load-session-state-lazy-module-macro-demand
                state
                func
                alias
                canonical
                summary
                locals)]
            [macro-demand : CompilerLoadLazyAliasDemand
              (if function-demand.direct
                (compiler-load-lazy-alias-demand-unknown)
                function-demand)]
            (compiler-load-lazy-alias-demand-merge
              macro-demand
              (compiler-load-session-state-lazy-expr-list-demand
                state
                (& args)
                alias
                canonical
                summary
                locals)))]
        [(Var name)
          (let
            [name-demand : CompilerLoadLazyAliasDemand
              (compiler-load-session-state-lazy-name-demand
                state
                name
                alias
                canonical
                summary
                locals
                true)]
            (if (or
              name-demand.direct
              (compiler-load-session-state-lazy-name-qualified-by-id?
                state
                name
                summary.module-id))
              (compiler-load-lazy-alias-demand-unknown)
              name-demand))]
        [_ (compiler-load-lazy-alias-demand-unknown)]))))

(define (compiler-load-lazy-module-macro-qualified-by?
  [state : (& CompilerLoadSessionState)]
  [call-id : i64]
  [module-id : i64]) : bool
  ;; A moduleless source file has a path-derived summary ID, but a caller can
  ;; still invoke its macro through the canonical dotted import ID. Keep that
  ;; import loaded when the macro target uses that spelling.
  (let
    [spanned : i64 (ast.ast-expr-span-wrapper-inner call-id)]
    (if (>= spanned 0)
      (compiler-load-lazy-module-macro-qualified-by? state spanned module-id)
      (match (ast.ast-node-get call-id)
        [(Call func _)
          (compiler-load-lazy-module-macro-qualified-by? state func module-id)]
        [(Var name)
          (compiler-load-session-state-lazy-name-qualified-by-id?
            state
            name
            module-id)]
        [_ false]))))

(define (compiler-load-lazy-decl-module-macro-qualified-by?
  [state : (& CompilerLoadSessionState)]
  [decl : (& ast.AstDecl)]
  [module-id : i64]) : bool
  (match decl
    [(ModuleBody _ body)
      (compiler-load-lazy-decl-list-module-macro-qualified-by?
        state
        (& (deref body))
        module-id)]
    [(Import decl-meta (Spec (Macro call-expr _) _ _ _ _))
      (compiler-load-lazy-module-macro-qualified-by? state call-expr module-id)]
    [(Unsafe inner)
      (compiler-load-lazy-decl-module-macro-qualified-by?
        state
        (& (deref inner))
        module-id)]
    [_ false]))

(define (compiler-load-lazy-decl-list-module-macro-qualified-by?
  [state : (& CompilerLoadSessionState)]
  [decls : (& ast.AstDeclList)]
  [module-id : i64]) : bool
  (match (ast.ast-decl-list-step decls)
    [(Nil) false]
    [(Cons decl rest)
      (or
        (compiler-load-lazy-decl-module-macro-qualified-by?
          state
          (& decl)
          module-id)
        (compiler-load-lazy-decl-list-module-macro-qualified-by?
          state
          (& rest)
          module-id))]))

(define (compiler-load-session-state-lazy-generated-meta-demand
  [state : (& CompilerLoadSessionState)]
  [meta : (& ast.AstGeneratedDeclMeta)]
  [alias : i64]
  [canonical : i64]
  [summary : (& summary CompilerLoadSurfaceSummary)]
  [locals : sym_i64_env.SymI64Env]) : CompilerLoadLazyAliasDemand
  (match meta
    [(No) (compiler-load-lazy-alias-demand-none)]
    [(Some _ _ args _)
      (compiler-load-session-state-lazy-expr-list-demand
        state
        (& args)
        alias
        canonical
        summary
        locals)]))

;; Each defdispatch variant names a function as a value reference does.
(define (compiler-load-session-state-lazy-dispatch-variants-demand
  [state : (& CompilerLoadSessionState)]
  [variants : (& variants ast.AstDispatchVariantList)]
  [alias : i64]
  [canonical : i64]
  [summary : (& summary CompilerLoadSurfaceSummary)]
  [locals : sym_i64_env.SymI64Env]) : CompilerLoadLazyAliasDemand
  (let
    [demand : CompilerLoadLazyAliasDemand
      (compiler-load-lazy-alias-demand-none)]
    (for [index (iterator.range 0 variants.len)]
      (match (ast.ast-dispatch-variant-list-get
        variants
        index
        (ast.ast-dispatch-variant-fallback))
        [(Variant _ name)
          (set!
            demand
            (compiler-load-lazy-alias-demand-merge
              demand
              (compiler-load-session-state-lazy-name-demand
                state
                name
                alias
                canonical
                summary
                locals
                true)))]))
    demand))

(define (compiler-load-session-state-lazy-decl-demand-inner
  [state : (& CompilerLoadSessionState)]
  [decl : (& ast.AstDecl)]
  [alias : i64]
  [canonical : i64]
  [summary : (& summary CompilerLoadSurfaceSummary)]
  [locals : sym_i64_env.SymI64Env]) : CompilerLoadLazyAliasDemand
  (match (owned_view.compiler-owned-reference-shared-view decl)
    [(or (Module _) (IncludeStr _ _) (IncludeStrComptime _ _)
         (IncludeStrLzss _ _) (IncludeBin _ _))
      (compiler-load-lazy-alias-demand-none)]
    [(DefDispatch _ _ variants)
      (compiler-load-session-state-lazy-dispatch-variants-demand
        state
        (& variants)
        alias
        canonical
        summary
        locals)]
    [(ModuleBody _ body)
      (compiler-load-session-state-lazy-decl-list-demand
        state
        (& (deref body))
        alias
        canonical
        summary
        locals)]
    [(Def decl-meta _ maybe-ty body)
      (compiler-load-lazy-alias-demand-merge
        (compiler-load-session-state-lazy-maybe-type-demand
          state
          (& maybe-ty)
          alias
          canonical
          summary
          locals)
        (compiler-load-session-state-lazy-expr-demand
          state
          body
          alias
          canonical
          summary
          locals))]
    [(DefFn decl-meta _ params ret body _)
      (compiler-load-lazy-alias-demand-merge
        (compiler-load-session-state-lazy-param-list-demand
          state
          params
          alias
          canonical
          summary
          locals)
        (compiler-load-lazy-alias-demand-merge
          (compiler-load-session-state-lazy-type-demand
            state
            ret
            alias
            canonical
            summary
            locals)
          (compiler-load-session-state-lazy-expr-demand
            state
            body
            alias
            canonical
            summary
            (compiler-load-session-state-lazy-param-list-locals
              state
              (& params)
              locals))))]
    [(DefMacro decl-meta _ params ret body)
      (if (compiler-load-session-state-lazy-qualified-observer-exhaustive?
        state)
        (compiler-load-lazy-alias-demand-merge
          (compiler-load-session-state-lazy-macro-param-list-demand
            state
            params
            alias
            canonical
            summary
            locals)
          (compiler-load-lazy-alias-demand-merge
            (compiler-load-session-state-lazy-type-demand
              state
              ret
              alias
              canonical
              summary
              locals)
            (compiler-load-session-state-lazy-expr-demand
              state
              body
              alias
              canonical
              summary
              (compiler-load-session-state-lazy-macro-param-list-locals
                state
                (& params)
                locals))))
        (compiler-load-lazy-alias-demand-unknown))]
    ;; These name other modules through their types; only a cleanup owner's
    ;; hooks and a typed varargs tail are not walked, so those stay eager.
    ;; Outside a cleanup owner the checker rejects hooks unresolved (#9682).
    [(Extern decl-meta _ _ metadata ty)
      (match (__tl-box-place metadata)
        [(Metadata (CVarargsTyped _) _ _ _ _)
          (compiler-load-lazy-alias-demand-unknown)]
        [_
          (compiler-load-session-state-lazy-type-demand
            state
            ty
            alias
            canonical
            summary
            locals)])]
    [(or (DefEnum _ _ cleanup variants)
         (DefEnumLifetimes _ _ _ cleanup variants))
      (if (ast.ast-enum-cleanup? cleanup)
        (compiler-load-lazy-alias-demand-unknown)
        (compiler-load-session-state-lazy-variant-list-demand
          state
          (& variants)
          alias
          canonical
          summary
          locals))]
    [(or (DefStruct _ _ _ cleanup fields)
         (DefStructLifetimes _ _ _ _ cleanup fields))
      (if (ast.ast-struct-cleanup? cleanup)
        (compiler-load-lazy-alias-demand-unknown)
        (compiler-load-session-state-lazy-field-list-demand
          state
          (& fields)
          alias
          canonical
          summary
          locals))]
    [(Import decl-meta (Spec (Macro call-expr _) _ _ _ _))
      (compiler-load-session-state-lazy-module-macro-demand
        state
        call-expr
        alias
        canonical
        summary
        locals)]
    [(Import decl-meta (Spec (MacroDecls _ _) _ _ _ _))
      (compiler-load-lazy-alias-demand-unknown)]
    [(Import decl-meta _) (compiler-load-lazy-alias-demand-none)]
    [(Test _ body _ _)
      (compiler-load-session-state-lazy-expr-demand
        state
        body
        alias
        canonical
        summary
        locals)]
    [(Unsafe inner)
      ;; ast-decl-comptime-only? and ast-decl-generated-meta recurse through
      ;; Unsafe, so the outer dispatcher has already accounted for metadata.
      (compiler-load-session-state-lazy-decl-demand-inner
        state
        (& (deref inner))
        alias
        canonical
        summary
        locals)]
    ;; A future declaration shape might hide references. Keep it conservative.
    [_ (compiler-load-lazy-alias-demand-unknown)]))

(define (compiler-load-session-state-lazy-decl-demand
  [state : (& CompilerLoadSessionState)]
  [decl : (& ast.AstDecl)]
  [alias : i64]
  [canonical : i64]
  [summary : (& summary CompilerLoadSurfaceSummary)]
  [locals : sym_i64_env.SymI64Env]) : CompilerLoadLazyAliasDemand
  (if (ast.ast-decl-comptime-only? decl)
    (if (compiler-load-session-state-lazy-qualified-observer-exhaustive? state)
      (compiler-load-lazy-alias-demand-merge
        (compiler-load-session-state-lazy-generated-meta-demand
          state
          (& (ast.ast-decl-generated-meta decl))
          alias
          canonical
          summary
          locals)
        (compiler-load-session-state-lazy-decl-demand-inner
          state
          decl
          alias
          canonical
          summary
          locals))
      (compiler-load-lazy-alias-demand-unknown))
    (compiler-load-session-state-lazy-decl-demand-inner
      state
      decl
      alias
      canonical
      summary
      locals)))

(define (compiler-load-session-state-lazy-decl-list-demand
  [state : (& CompilerLoadSessionState)]
  [decls : (& ast.AstDeclList)]
  [alias : i64]
  [canonical : i64]
  [summary : (& summary CompilerLoadSurfaceSummary)]
  [locals : sym_i64_env.SymI64Env]) : CompilerLoadLazyAliasDemand
  (match (ast.ast-decl-list-step decls)
    [(Nil) (compiler-load-lazy-alias-demand-none)]
    [(Cons decl rest)
      (let
        [head : CompilerLoadLazyAliasDemand
          (compiler-load-session-state-lazy-decl-demand
            state
            (& decl)
            alias
            canonical
            summary
            locals)]
        ;; Every policy loads on a qualified use too; only an observer reads on.
        (if (or
          head.unknown
          (and
            head.qualified
            (not
              (compiler-load-session-state-lazy-qualified-observer-active?
                state))))
          head
          (compiler-load-lazy-alias-demand-merge
            head
            (compiler-load-session-state-lazy-decl-list-demand
              state
              (& rest)
              alias
              canonical
              summary
              locals))))]))

(define (compiler-load-lazy-empty-surface-summary) : CompilerLoadSurfaceSummary
  ;; The first structural pass only decides whether a qualified or unresolved
  ;; use already forces loading. It deliberately has no visible names, so a
  ;; possible direct-name use still asks the real summary cache for policy.
  (CompilerLoadSurfaceSummary
    cbi.compiler-builtin-id-fix-empty
    cbi.compiler-builtin-id-fix-empty
    false
    false
    cbi.compiler-builtin-id-fix-empty
    ""
    ""
    (compiler-load-surface-import-list-empty)
    (compiler-load-surface-decl-list-empty)
    false
    false
    false
    false
    (CompilerLoadLazyImportDirect)))

(define (compiler-load-leading-plain-import? [decl : (& ast.AstDecl)]) : bool
  (match decl
    [(Module _) true]
    [(Import _ (Spec kind _ _ _ _))
      (not (compiler-load-macro-import-kind? kind))]
    [_ false]))

;; What lazy-import demand scans for every import of a file. Imports are
;; collected before a module's other forms (SPEC 4.4.4), so a use or macro
;; anywhere in the file can need an import, wherever the import is written.
;; Leading plain imports cannot demand an alias, so each file drops them once.
(define (compiler-load-importer-scan-decls [decls : (& ast.AstDeclList)]) : ast.AstDeclList
  (match (ast.ast-decl-list-step decls)
    [(Nil) (ast.ast-decl-list-new)]
    [(Cons decl rest)
      (if (compiler-load-leading-plain-import? (& decl))
        (compiler-load-importer-scan-decls (& rest))
        (owned_view.compiler-owned-reference-shared-view decls))]))

(define (compiler-load-session-state-lazy-import-preload-demand
  [state : (& CompilerLoadSessionState)]
  [candidate : bool]
  [alias : ast.AstMaybeImportAlias]
  [rest : (& ast.AstDeclList)]
  [pools : ast.AstNodePoolContext]) : CompilerLoadLazyAliasDemand
  ;; Most real module imports are immediately used through `alias.member`.
  ;; Such use (and any unresolved generated use) must load anyway, so avoid a
  ;; speculative second parse that only creates a summary we cannot use.
  ;; Direct names remain summary-driven because their ownership and policy are
  ;; part of the imported module surface.
  (let
    [saved : ast.AstPoolSelection (ast.ast-pool-selection-save)]
    [_install-pools : unit
      (unsafe
        (ast.ast-node-pool-context-install! pools))]
    [result : CompilerLoadLazyAliasDemand
      (if candidate
        (match alias
          [(Some alias-name)
            (let
              [bound-6 (compiler-load-lazy-empty-surface-summary)]
              (compiler-load-session-state-lazy-decl-list-demand
                state
                rest
                alias-name
                cbi.compiler-builtin-id-fix-empty
                bound-6
                (sym_i64_env.sym-i64-empty)))]
          [(No) (compiler-load-lazy-alias-demand-none)])
        (compiler-load-lazy-alias-demand-none))]
    (unsafe
      (ast.ast-pool-selection-restore! saved))
    result))

;; Serial/test compatibility adapter. Stateful loader traversal must use
;; compiler-load-session-state-lazy-import-preload-demand directly.
(define (compiler-load-lazy-import-preload-demand
  [candidate : bool]
  [alias : ast.AstMaybeImportAlias]
  [rest : (& ast.AstDeclList)]
  [pools : ast.AstNodePoolContext]) : CompilerLoadLazyAliasDemand
  (compiler-load-session-state-lazy-import-preload-demand
    (& compiler-load-active-session-state)
    candidate
    alias
    rest
    pools))

(define (compiler-load-session-state-lazy-import-preload-candidate?
  [load-state : (& CompilerLoadSessionState)]
  [importer-path : (& str)]
  [kind : ast.AstImportKind]
  [alias : ast.AstMaybeImportAlias]) : bool
  (and
    (compiler-load-session-state-lazy-imports-enabled? load-state)
    (not (compiler-load-prelude-importer? importer-path))
    (match kind
      [(Module) true]
      [_ false])
    (match alias
      [(Some _) true]
      [(No) false])))

;; Serial/test compatibility adapter. Stateful loader traversal must use the
;; session-explicit candidate above.
(define (compiler-load-lazy-import-preload-candidate?
  [importer-path : (& str)]
  [kind : ast.AstImportKind]
  [alias : ast.AstMaybeImportAlias]) : bool
  (compiler-load-session-state-lazy-import-preload-candidate?
    (& compiler-load-active-session-state)
    importer-path
    kind
    alias))

(define (compiler-load-lazy-import-preload-summary-with-state-and-pools
  [load-state : (& CompilerLoadSessionState)]
  [resolved : (& str)]
  [resolved-id : i64]
  [stdlib-roots : (& svec.Vec)]
  [expected-module : ast.AstMaybeModuleName]
  [import-root : (& str)]
  [cfgs : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]) : unit
  (compiler-load-surface-summary-ensure-with-pools
    load-state
    resolved
    resolved-id
    stdlib-roots
    expected-module
    import-root
    cfgs
    pools))

(define (compiler-load-lazy-import-preload-summary-with-pools
  [resolved : (& str)]
  [resolved-id : i64]
  [stdlib-roots : (& svec.Vec)]
  [expected-module : ast.AstMaybeModuleName]
  [import-root : (& str)]
  [cfgs : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]) : unit
  (compiler-load-lazy-import-preload-summary-with-state-and-pools
    (& (compiler-load-active-session-state-shared-view))
    resolved
    resolved-id
    stdlib-roots
    expected-module
    import-root
    cfgs
    pools))

;; A moduleless import target reachable only next to its importer (neither
;; stdlib-prefixed nor under a configured root) is the dotted successor of a
;; legacy string-path import: its declarations belong to the importing
;; compilation and must be typechecked even while nothing references them.
;; Module-declared, stdlib, or root-resident targets are library units that
;; lazy loading may skip while they stay unused.
(define (compiler-load-lazy-import-include-semantics?
  [summary : (& summary CompilerLoadSurfaceSummary)]
  [_resolved : (& str)]
  [stdlib-roots : (& svec.Vec)]) : bool
  (and
    (not summary.explicit-module)
    (not (compiler-load-stdlib-import? summary.source-path))
    (not
      (compiler-load-path-under-roots-from?
        ;; The summary retains the normalized spelling for this resolved ID.
        ;; Reuse it instead of rebuilding the same owner for every lazy check.
        summary.source-path
        stdlib-roots
        (svec.len stdlib-roots)))))

(define (compiler-load-lazy-import-skip-with-state?
  [load-state : (& CompilerLoadSessionState)]
  [importer-path : (& str)]
  [kind : ast.AstImportKind]
  [resolved : (& str)]
  [resolved-id : i64]
  [expected-module : ast.AstMaybeModuleName]
  [alias : ast.AstMaybeImportAlias]
  [rest : (& ast.AstDeclList)]
  [pools : ast.AstNodePoolContext]
  [preload-demand : CompilerLoadLazyAliasDemand]
  [stdlib-roots : (& svec.Vec)]) : bool
  (let
    [saved : ast.AstPoolSelection (ast.ast-pool-selection-save)]
    [_install-pools : unit
      (unsafe
        (ast.ast-node-pool-context-install! pools))]
    [result : bool
      (if (or
        (not (compiler-load-session-state-lazy-imports-enabled? load-state))
        (compiler-load-prelude-importer? importer-path))
        false
        (match (compiler-load-session-state-surface-summary-find-source
          load-state
          resolved-id)
          [(CompilerLoadNoSurfaceSummary) false]
          [(CompilerLoadSomeSurfaceSummary summary)
            (if (compiler-load-lazy-import-include-semantics?
              summary
              (& (string.copy resolved))
              stdlib-roots)
              false
              (let
                [policy : CompilerLoadLazyImportPolicy summary.lazy-policy]
                (match kind
                  [(Module)
                    (let
                      [import-module-id : i64
                        (match expected-module
                          [(Some module-id) module-id]
                          [(No) summary.module-id])]
                      ;; The full canonical path a use may spell (SPEC 4.4.3): a
                      ;; declared module keeps its declaration identity, while a
                      ;; moduleless source takes the identity this import gives
                      ;; it. Its speculative summary ID is only path-derived.
                      [canonical-id : i64
                        (if summary.explicit-module
                          summary.declaration-module-id
                          import-module-id)]
                      (if (compiler-load-lazy-decl-list-module-macro-qualified-by?
                        load-state
                        rest
                        import-module-id)
                        false
                        (match alias
                          [(Some alias-name)
                            (match policy
                              [(CompilerLoadLazyImportEager) false]
                              [(CompilerLoadLazyImportQualified)
                                (not
                                  (compiler-load-lazy-alias-demand-requires-load?
                                    policy
                                    (compiler-load-session-state-lazy-decl-list-demand
                                      load-state
                                      rest
                                      alias-name
                                      canonical-id
                                      summary
                                      (sym_i64_env.sym-i64-empty))))]
                              [(CompilerLoadLazyImportDirect)
                                (if preload-demand.direct
                                  false
                                  (not
                                    (compiler-load-lazy-alias-demand-requires-load?
                                      policy
                                      (compiler-load-session-state-lazy-decl-list-demand
                                        load-state
                                        rest
                                        alias-name
                                        canonical-id
                                        summary
                                        (sym_i64_env.sym-i64-empty)))))])]
                          [(No) false])))]
                  [_ false])))]))]
    (unsafe
      (ast.ast-pool-selection-restore! saved))
    result))

(define (compiler-load-lazy-import-skip?
  [importer-path : (& str)]
  [kind : ast.AstImportKind]
  [resolved : (& str)]
  [resolved-id : i64]
  [expected-module : ast.AstMaybeModuleName]
  [alias : ast.AstMaybeImportAlias]
  [rest : (& ast.AstDeclList)]
  [pools : ast.AstNodePoolContext]
  [preload-demand : CompilerLoadLazyAliasDemand]
  [stdlib-roots : (& svec.Vec)]) : bool
  (compiler-load-lazy-import-skip-with-state?
    (& compiler-load-active-session-state)
    importer-path
    kind
    resolved
    resolved-id
    expected-module
    alias
    rest
    pools
    preload-demand
    stdlib-roots))

(define (compiler-load-surface-zero-span) : ast.AstSourceSpan
  (ast.ast-source-span 0 0 0 0))

(define (compiler-load-surface-module-maybe
  [module-name : ast.AstMaybeModuleName]) : CompilerLoadSurfaceMaybeString
  (match module-name
    [(No) (CompilerLoadSurfaceNoString)]
    [(Some name) (CompilerLoadSurfaceSomeString (ci.intern-str name))]))

(define (compiler-load-surface-alias-maybe [alias : ast.AstMaybeImportAlias]) : CompilerLoadSurfaceMaybeString
  (match alias
    [(No) (CompilerLoadSurfaceNoString)]
    [(Some name) (CompilerLoadSurfaceSomeString (ci.intern-str name))]))

(define (compiler-load-surface-import-kind [kind : ast.AstImportKind]) : CompilerLoadSurfaceImportKind
  (match kind
    [(or (Module) (ModuleAll) (ModuleItem _)) (CompilerLoadSurfaceImportModule)]
    [(Macro _ _) (CompilerLoadSurfaceImportMacro)]
    [(MacroDecls _ _) (CompilerLoadSurfaceImportMacroDecls)]))

(define (compiler-load-surface-import-decl-emitting? [kind : ast.AstImportKind]) : bool
  (match kind
    [(MacroDecls _ _) true]
    [_ false]))

(define (compiler-load-surface-import-default-alias
  [kind : ast.AstImportKind]
  [import-path : (& str)]) : CompilerLoadSurfaceMaybeString
  (match kind
    [(Module)
      (CompilerLoadSurfaceSomeString
        (parser.parse-ast-dotted-import-default-alias import-path))]
    [_ (CompilerLoadSurfaceNoString)]))

(define (compiler-load-surface-macro-result-kind [ret : (& ast.AstType)]) : CompilerLoadSurfaceMacroResultKind
  (match ret
    [(Expr) (CompilerLoadSurfaceMacroExpr)]
    [(Var name)
      (cond
        [(or
            (= name cbi.compiler-builtin-id-fix-Expr)
            (= name cbi.compiler-builtin-id-fix-expr))
          (CompilerLoadSurfaceMacroExpr)]
        [(or
            (= name cbi.compiler-builtin-id-fix-Module)
            (= name cbi.compiler-builtin-id-fix-module))
          (CompilerLoadSurfaceMacroModule)]
        [(or
            (= name cbi.compiler-builtin-id-fix-Decls)
            (= name cbi.compiler-builtin-id-fix-decls))
          (CompilerLoadSurfaceMacroDecls)]
        [else (CompilerLoadSurfaceMacroOther)])]
    [_ (CompilerLoadSurfaceMacroOther)]))

(define (compiler-load-surface-macro-result-decl-emitting?
  [ret : (& ast.AstType)]) : bool
  (match (compiler-load-surface-macro-result-kind ret)
    [(or (CompilerLoadSurfaceMacroModule) (CompilerLoadSurfaceMacroDecls)) true]
    [_ false]))

(define (compiler-load-surface-fn-export? [export : ast.AstFnExport]) : bool
  (match export
    [(No) false]
    [(Export _) true]))

(define (compiler-load-surface-generated-meta?
  [meta : (& ast.AstGeneratedDeclMeta)]) : bool
  (match meta
    [(No) false]
    [(Some _ _ _ _) true]))

(define (compiler-load-surface-field-list-cleanup?
  [fields : (& fields ast.AstFieldDefList)]) : bool
  (compiler-load-surface-field-list-cleanup-at? (& fields)))

(define (compiler-load-surface-field-list-cleanup-at?
  [fields : (& fields ast.AstFieldDefList)]) : bool
  (for [index (iterator.range 0 (ast.ast-field-def-list-len fields))]
    (match (ast.ast-field-def-list-get
      fields
      index
      (ast.ast-field-def-fallback))
      [(Def _ _ cleanup _)
        (when (ast.ast-field-cleanup? cleanup) (return true))
        unit]))
  false)

(define (compiler-load-surface-variant-payload-cleanup?
  [cleanups : (& ast.AstVariantPayloadCleanupList)]) : bool
  (compiler-load-surface-variant-payload-cleanup-at? cleanups))

(define (compiler-load-surface-variant-payload-cleanup-at?
  [cleanups : (& cleanups ast.AstVariantPayloadCleanupList)]) : bool
  (for [index
    (iterator.range 0 (ast.ast-variant-payload-cleanup-list-len cleanups))]
    (when
      (ast.ast-variant-payload-cleanup?
        (ast.ast-variant-payload-cleanup-list-get
          cleanups
          index
          (ast.ast-variant-payload-cleanup-fallback)))
      (return true))
    unit)
  false)

(define (compiler-load-surface-variant-list-cleanup?
  [variants : (& variants ast.AstVariantDefList)]) : bool
  (compiler-load-surface-variant-list-cleanup-at? (& variants)))

(define (compiler-load-surface-variant-list-cleanup-at?
  [variants : (& variants ast.AstVariantDefList)]) : bool
  (for [index (iterator.range 0 (ast.ast-variant-def-list-len variants))]
    (match (ast.ast-variant-def-list-get
      variants
      index
      (ast.ast-variant-def-fallback))
      [(Def _ _ cleanups)
        (when
          (compiler-load-surface-variant-payload-cleanup? (& cleanups))
          (return true))
        unit]))
  false)

(define (compiler-load-surface-counts-add
  [left : CompilerLoadSurfaceCounts]
  [right : CompilerLoadSurfaceCounts]) : CompilerLoadSurfaceCounts
  (CompilerLoadSurfaceCounts
    (+ left.imports right.imports)
    (+ left.decls right.decls)))

(define (compiler-load-surface-count-decl [decl : (& ast.AstDecl)]) : CompilerLoadSurfaceCounts
  (match decl
    [(Import _ _) (CompilerLoadSurfaceCounts 1 0)]
    [(Unsafe inner-box)
      (compiler-load-surface-count-decl (& (deref inner-box)))]
    [(ModuleBody _ body-box)
      (compiler-load-surface-count-decls (& (deref body-box)))]
    [(Module _) (CompilerLoadSurfaceCounts 0 0)]
    [_ (CompilerLoadSurfaceCounts 0 1)]))

(define (compiler-load-surface-count-decls [decls : (& ast.AstDeclList)]) : CompilerLoadSurfaceCounts
  (match (ast.ast-decl-list-step decls)
    [(Nil) (CompilerLoadSurfaceCounts 0 0)]
    [(Cons decl rest)
      (compiler-load-surface-counts-add
        (compiler-load-surface-count-decl (& decl))
        (compiler-load-surface-count-decls (& rest)))]))

(define (compiler-load-surface-build-empty [counts : CompilerLoadSurfaceCounts]) : CompilerLoadSurfaceBuild
  (CompilerLoadSurfaceBuild
    (__tl_make-array CompilerLoadSurfaceImport counts.imports)
    0
    (__tl_make-array CompilerLoadSurfaceDecl counts.decls)
    0
    false
    false
    false
    false))

(define (compiler-load-surface-build-add-import
  [build : CompilerLoadSurfaceBuild]
  [import-edge : CompilerLoadSurfaceImport]
  [decl-emitting : bool]) : CompilerLoadSurfaceBuild
  (let
    [index : i64 build.import-len]
    (set! (array-ref build.import-slots index) import-edge)
    (set! build.import-len (+ index 1))
    (set!
      build.has-decl-emitting-macro
      (or build.has-decl-emitting-macro decl-emitting))
    build))

(define (compiler-load-surface-build-add-decl
  [build : CompilerLoadSurfaceBuild]
  [decl : CompilerLoadSurfaceDecl]
  [has-test : bool]
  [has-export : bool]
  [has-generated : bool]
  [decl-emitting : bool]) : CompilerLoadSurfaceBuild
  (let
    [index : i64 build.decl-len]
    (set! (array-ref build.decl-slots index) decl)
    (CompilerLoadSurfaceBuild
      build.import-slots
      build.import-len
      build.decl-slots
      (+ index 1)
      (or build.has-tests has-test)
      (or build.has-export-metadata has-export)
      (or build.has-generated-decls has-generated)
      (or build.has-decl-emitting-macro decl-emitting))))

(define (compiler-load-surface-build-decl-inner
  [source-path : String]
  [module-id : i64]
  [decl : ast.AstDecl]
  [generated : bool]
  [was-unsafe : bool]
  [build : CompilerLoadSurfaceBuild]) : CompilerLoadSurfaceBuild
  (match decl
    [(Import decl-meta (Spec kind import-path module-name alias span))
      (compiler-load-surface-build-add-import
        build
        (CompilerLoadSurfaceImport
          (compiler-load-surface-import-kind kind)
          module-id
          source-path
          (string.copy import-path)
          (compiler-load-surface-module-maybe module-name)
          (compiler-load-surface-alias-maybe alias)
          (compiler-load-surface-import-default-alias kind (& import-path))
          (__tl-box-place span))
        (compiler-load-surface-import-decl-emitting? kind))]
    [(Def decl-meta name maybe-ty _)
      (compiler-load-surface-build-add-decl
        build
        (CompilerLoadSurfaceDecl
          (CompilerLoadSurfaceValue)
          name
          module-id
          (CompilerLoadSurfaceValueSignature maybe-ty)
          (CompilerLoadSurfaceMacroOther)
          false
          false
          generated
          was-unsafe
          (compiler-load-surface-zero-span))
        false
        false
        generated
        false)]
    [(DefFn decl-meta name params ret _ metadata)
      (let
        [has-export : bool
          (compiler-load-surface-fn-export?
            (ast.ast-fn-metadata-export (& metadata)))]
        (compiler-load-surface-build-add-decl
          build
          (CompilerLoadSurfaceDecl
            (CompilerLoadSurfaceFunction)
            name
            module-id
            (CompilerLoadSurfaceFunctionSignature params ret)
            (CompilerLoadSurfaceMacroOther)
            false
            has-export
            generated
            was-unsafe
            (compiler-load-surface-zero-span))
          false
          has-export
          generated
          false))]
    [(Extern decl-meta name kind meta ty)
      (compiler-load-surface-build-add-decl
        build
        (CompilerLoadSurfaceDecl
          (CompilerLoadSurfaceExtern)
          name
          module-id
          (CompilerLoadSurfaceExternSignature kind (deref meta) ty)
          (CompilerLoadSurfaceMacroOther)
          false
          false
          generated
          was-unsafe
          (compiler-load-surface-zero-span))
        false
        false
        generated
        false)]
    [(DefStruct decl-meta name repr cleanup fields)
      (let
        [has-cleanup : bool
          (or
            (ast.ast-struct-cleanup? cleanup)
            (compiler-load-surface-field-list-cleanup? fields))]
        (compiler-load-surface-build-add-decl
          build
          (CompilerLoadSurfaceDecl
            (CompilerLoadSurfaceStruct)
            name
            module-id
            (CompilerLoadSurfaceStructSignature
              (ast.ast-lifetime-list-new)
              repr
              cleanup
              (ast.ast-decl-meta-aggregate-markers (& decl-meta))
              fields)
            (CompilerLoadSurfaceMacroOther)
            has-cleanup
            false
            generated
            was-unsafe
            (compiler-load-surface-zero-span))
          false
          false
          generated
          false))]
    [(DefStructLifetimes decl-meta name lifetimes repr cleanup fields)
      (let
        [has-cleanup : bool
          (or
            (ast.ast-struct-cleanup? cleanup)
            (compiler-load-surface-field-list-cleanup? fields))]
        (compiler-load-surface-build-add-decl
          build
          (CompilerLoadSurfaceDecl
            (CompilerLoadSurfaceStruct)
            name
            module-id
            (CompilerLoadSurfaceStructSignature
              lifetimes
              repr
              cleanup
              (ast.ast-decl-meta-aggregate-markers (& decl-meta))
              fields)
            (CompilerLoadSurfaceMacroOther)
            has-cleanup
            false
            generated
            was-unsafe
            (compiler-load-surface-zero-span))
          false
          false
          generated
          false))]
    [(DefEnum decl-meta name cleanup variants)
      (let
        [has-cleanup : bool
          (or
            (ast.ast-enum-cleanup? cleanup)
            (compiler-load-surface-variant-list-cleanup? variants))]
        (compiler-load-surface-build-add-decl
          build
          (CompilerLoadSurfaceDecl
            (CompilerLoadSurfaceEnum)
            name
            module-id
            (CompilerLoadSurfaceEnumSignature
              (ast.ast-lifetime-list-new)
              cleanup
              (ast.ast-decl-meta-aggregate-markers (& decl-meta))
              variants)
            (CompilerLoadSurfaceMacroOther)
            has-cleanup
            false
            generated
            was-unsafe
            (compiler-load-surface-zero-span))
          false
          false
          generated
          false))]
    [(DefEnumLifetimes decl-meta name lifetimes cleanup variants)
      (let
        [has-cleanup : bool
          (or
            (ast.ast-enum-cleanup? cleanup)
            (compiler-load-surface-variant-list-cleanup? variants))]
        (compiler-load-surface-build-add-decl
          build
          (CompilerLoadSurfaceDecl
            (CompilerLoadSurfaceEnum)
            name
            module-id
            (CompilerLoadSurfaceEnumSignature
              lifetimes
              cleanup
              (ast.ast-decl-meta-aggregate-markers (& decl-meta))
              variants)
            (CompilerLoadSurfaceMacroOther)
            has-cleanup
            false
            generated
            was-unsafe
            (compiler-load-surface-zero-span))
          false
          false
          generated
          false))]
    [(DefMacro decl-meta name params ret body-box)
      (let
        [result-kind : CompilerLoadSurfaceMacroResultKind
          (compiler-load-surface-macro-result-kind (& ret))]
        [decl-emitting : bool
          (compiler-load-surface-macro-result-decl-emitting? (& ret))]
        (compiler-load-surface-build-add-decl
          build
          (CompilerLoadSurfaceDecl
            (CompilerLoadSurfaceMacro)
            name
            module-id
            (CompilerLoadSurfaceMacroSignature params ret body-box)
            result-kind
            false
            false
            generated
            was-unsafe
            (compiler-load-surface-zero-span))
          false
          false
          generated
          decl-emitting))]
    [(DefDispatch decl-meta name variants)
      (compiler-load-surface-build-add-decl
        build
        (CompilerLoadSurfaceDecl
          (CompilerLoadSurfaceDispatch)
          name
          module-id
          (CompilerLoadSurfaceDispatchSignature variants)
          (CompilerLoadSurfaceMacroOther)
          false
          false
          generated
          was-unsafe
          (compiler-load-surface-zero-span))
        false
        false
        generated
        false)]
    [(Test name _ _ span)
      (compiler-load-surface-build-add-decl
        build
        (CompilerLoadSurfaceDecl
          (CompilerLoadSurfaceTest)
          name
          module-id
          (CompilerLoadSurfaceNoSignature)
          (CompilerLoadSurfaceMacroOther)
          false
          false
          generated
          was-unsafe
          span)
        true
        false
        generated
        false)]
    [(IncludeStr name _)
      (compiler-load-surface-build-add-decl
        build
        (CompilerLoadSurfaceDecl
          (CompilerLoadSurfaceIncludeStr)
          name
          module-id
          (CompilerLoadSurfaceNoSignature)
          (CompilerLoadSurfaceMacroOther)
          false
          false
          generated
          was-unsafe
          (compiler-load-surface-zero-span))
        false
        false
        generated
        false)]
    [(IncludeStrComptime name _)
      (compiler-load-surface-build-add-decl
        build
        (CompilerLoadSurfaceDecl
          (CompilerLoadSurfaceIncludeStrComptime)
          name
          module-id
          (CompilerLoadSurfaceNoSignature)
          (CompilerLoadSurfaceMacroExpr)
          false
          false
          generated
          was-unsafe
          (compiler-load-surface-zero-span))
        false
        false
        generated
        false)]
    [(or (IncludeStrLzss name _) (IncludeBin name _))
      (compiler-load-surface-build-add-decl
        build
        (CompilerLoadSurfaceDecl
          (CompilerLoadSurfaceIncludeBin)
          name
          module-id
          (CompilerLoadSurfaceNoSignature)
          (CompilerLoadSurfaceMacroOther)
          false
          false
          generated
          was-unsafe
          (compiler-load-surface-zero-span))
        false
        false
        generated
        false)]
    [(Unsafe inner-box)
      (compiler-load-surface-build-decl
        source-path
        module-id
        (& (deref inner-box))
        generated
        true
        build)]
    [(ModuleBody nested-module body-box)
      (compiler-load-surface-build-decls-into
        source-path
        nested-module
        (& (deref body-box))
        build)]
    [(Module _) build]
    [_ build]))

(define (compiler-load-surface-build-decl
  [source-path : String]
  [module-id : i64]
  [decl : (& ast.AstDecl)]
  [generated : bool]
  [was-unsafe : bool]
  [build : CompilerLoadSurfaceBuild]) : CompilerLoadSurfaceBuild
  (compiler-load-surface-build-decl-inner
    source-path
    module-id
    (ast.clone-ast-decl decl)
    (or
      generated
      (compiler-load-surface-generated-meta?
        (& (ast.ast-decl-generated-meta decl))))
    was-unsafe
    build))

(define (compiler-load-surface-build-decls-into
  [source-path : String]
  [module-id : i64]
  [decls : (& ast.AstDeclList)]
  [build : CompilerLoadSurfaceBuild]) : CompilerLoadSurfaceBuild
  (match (ast.ast-decl-list-step decls)
    [(Nil) build]
    [(Cons decl rest-box)
      (let
        [rest : ast.AstDeclList rest-box]
        (match (& decl)
          [(Module next-module)
            (compiler-load-surface-build-decls-into
              (string.copy source-path)
              next-module
              (& rest)
              build)]
          [(ModuleBody nested-module body-box)
            (compiler-load-surface-build-decls-into
              (string.copy source-path)
              module-id
              (& rest)
              (compiler-load-surface-build-decls-into
                source-path
                nested-module
                body-box
                build))]
          [_
            (compiler-load-surface-build-decls-into
              (string.copy source-path)
              module-id
              (& rest)
              (compiler-load-surface-build-decl
                source-path
                module-id
                (& decl)
                false
                false
                build))]))]))

(define (compiler-load-surface-build-decls
  [source-path : String]
  [module-id : i64]
  [decls : (& ast.AstDeclList)]) : CompilerLoadSurfaceBuild
  (compiler-load-surface-build-decls-into
    source-path
    module-id
    decls
    (compiler-load-surface-build-empty
      (compiler-load-surface-count-decls decls))))

(define (compiler-load-surface-summary-from-decls
  [path : (& str)]
  [source-path-id : i64]
  [root-id : (& str)]
  [module-id : i64]
  [declaration-module-id : i64]
  [explicit-module : bool]
  [qualified-load : bool]
  [decls : (& ast.AstDeclList)]) : CompilerLoadSurfaceSummary
  (let
    [source-path : String (compiler-load-normalize-path path)]
    [build : CompilerLoadSurfaceBuild
      (compiler-load-surface-build-decls
        (string.copy source-path)
        module-id
        decls)]
    (CompilerLoadSurfaceSummary
      module-id
      declaration-module-id
      explicit-module
      qualified-load
      source-path-id
      source-path
      (compiler-load-normalize-path root-id)
      (CompilerLoadSurfaceImportList build.import-slots build.import-len)
      (CompilerLoadSurfaceDeclList
        (ast.ast-place-shared-view build.decl-slots)
        build.decl-len)
      build.has-tests
      build.has-export-metadata
      build.has-generated-decls
      build.has-decl-emitting-macro
      (compiler-load-surface-lazy-policy
        (& (CompilerLoadSurfaceDeclList build.decl-slots build.decl-len))
        build.has-tests
        build.has-export-metadata
        build.has-generated-decls
        build.has-decl-emitting-macro))))

(define (compiler-load-surface-summary-build
  [path : (& str)]
  [source-path-id : i64]
  [root-id : (& str)]
  [program : (& ast.AstProgram)]
  [fallback-id : i64]
  [qualified-load : bool]) : ResultCompilerLoadSurfaceSummary
  (match (owned_view.compiler-owned-reference-shared-view program)
    [(Program decls-box)
      (let
        [decls : ast.AstDeclList (deref decls-box)]
        [source-module : String (compiler-load-decls-source-module (& decls))]
        (match (compiler-load-decls-module-id
          (string.copy path)
          (& decls)
          fallback-id)
          [(Ok _ module-id)
            (let
              [_
                (try
                  (compiler-load-check-dotted-import-aliases
                    (string.copy path)
                    (& decls)
                    (& source-module)))]
              (Ok
                (compiler-load-surface-summary-from-decls
                  path
                  source-path-id
                  root-id
                  module-id
                  module-id
                  (compiler-load-decl-list-has-module? decls)
                  qualified-load
                  (& decls))))]
          [(Err diag) (Err diag)]))]))

(define (compiler-load-decl-defines-selected-item?
  [decl : (& ast.AstDecl)]
  [item : i64]) : bool
  (match (ast.ast-decl-unwrapped decl)
    [(or (Def _ name _ _) (DefFn _ name _ _ _ _) (DefMacro _ name _ _ _)
         (DefDispatch _ name _) (Extern _ name _ _ _) (DefStruct _ name _ _ _)
         (DefStructLifetimes _ name _ _ _ _))
      (= name item)]
    [(or (DefEnum _ name _ variants) (DefEnumLifetimes _ name _ _ variants))
      (or
        (= name item)
        (compiler-load-lazy-surface-variant-direct-name? (& variants) item))]
    [_ false]))

(define (compiler-load-module-defines-selected-item?
  [decls : (& decls ast.AstDeclList)]
  [target-module : i64]
  [item : i64]) : bool
  (let
    [count : i64 (ast.ast-decl-list-len decls)]
    [cur-module : i64 cbi.compiler-builtin-id-fix-empty]
    (for [index (iterator.range 0 count)]
      (let
        [decl : (& decls ast.AstDecl)
          (& (array-ref decls.slots (+ decls.offset index)))]
        (match decl
          [(Module next-module) (set! cur-module next-module)]
          [_
            (when
              (and
                (= cur-module target-module)
                (compiler-load-decl-defines-selected-item? decl item))
              (return true))])))
    false))

(define (compiler-load-selected-item-present?
  [kind : ast.AstImportKind]
  [expected-module : ast.AstMaybeModuleName]
  [decls : (& ast.AstDeclList)]) : bool
  (match kind
    [(ModuleItem item)
      (match expected-module
        [(Some target-module)
          (compiler-load-module-defines-selected-item? decls target-module item)]
        [(No) false])]
    [_ true]))

;; A module-scope generator parses as an import whose kind carries the macro
;; call. Until the fixed-point expansion has run it, the module's parsed
;; declarations are not its final export set.
(define (compiler-load-decl-pending-generator? [decl : (& ast.AstDecl)]) : bool
  (match (ast.ast-decl-unwrapped decl)
    [(Import _ (Spec kind _ _ _ _))
      (match kind
        [(or (Macro _ _) (MacroDecls _ _)) true]
        [_ false])]
    [_ false]))

(define (compiler-load-module-has-pending-generator?
  [decls : (& decls ast.AstDeclList)]
  [target-module : i64]) : bool
  (let
    [count : i64 (ast.ast-decl-list-len decls)]
    [cur-module : i64 cbi.compiler-builtin-id-fix-empty]
    (for [index (iterator.range 0 count)]
      (let
        [decl : (& decls ast.AstDecl)
          (& (array-ref decls.slots (+ decls.offset index)))]
        (match decl
          [(Module next-module) (set! cur-module next-module)]
          [_
            (when
              (and
                (= cur-module target-module)
                (compiler-load-decl-pending-generator? decl))
              (return true))])))
    false))

;; Load-time policy for both the source and the package walker. A selected item
;; missing from a module that still has a pending generator is not an error
;; yet: `compiler-load-check-expanded-unqualified-imports` requires every
;; selected item against the completed expansion, which always runs for a
;; program that contains a generator. A module without generators has its final
;; declarations now, so its missing items keep failing here.
(define (compiler-load-selected-item-present-or-pending?
  [kind : ast.AstImportKind]
  [expected-module : ast.AstMaybeModuleName]
  [decls : (& ast.AstDeclList)]) : bool
  (if (compiler-load-selected-item-present? kind expected-module decls)
    true
    (match kind
      [(ModuleItem _)
        (match expected-module
          [(Some target-module)
            (compiler-load-module-has-pending-generator? decls target-module)]
          [(No) false])]
      [_ false])))

(define (compiler-load-expected-module-seen?
  [seen : sym_i64_env.SymI64Env]
  [expected-module : ast.AstMaybeModuleName]) : bool
  (match expected-module
    [(Some module-id) (sym_i64_env.sym-i64-contains-id seen module-id)]
    [(No) false]))

(define (compiler-load-missing-selected-item-message
  [module-name : String]
  [kind : ast.AstImportKind])
  (:cold) : String
  (match kind
    [(ModuleItem item)
      (str_cat.str-cat
        "compiler-load: module '"
        (str_cat.str-cat
          module-name
          (str_cat.str-cat
            "' has no selected item '"
            (str_cat.str-cat (ci.intern-str item) "'"))))]
    [_ "compiler-load: missing selected import item"]))

(define (compiler-load-alias-decl-list
  [kind : ast.AstImportKind]
  [import-path : String]
  [expected-module : ast.AstMaybeModuleName]
  [alias : ast.AstMaybeImportAlias]
  [span : ast.AstSourceSpan]
  [source : (& ast.AstDeclList)]
  [rest : ast.AstDeclList]) : ast.AstDeclList
  (match alias
    [(Some _)
      (compiler-load-decl-list-prepend-from-source
        (&
          (Import
            (ast.ast-decl-meta-runtime-shared-view)
            (Spec kind import-path expected-module alias (box span))))
        source
        rest)]
    [(No) rest]))

(define (compiler-load-alias-path-list
  [importer-path : String]
  [importer-path-id : i64]
  [importer-decl-owner-id : i64]
  [alias : ast.AstMaybeImportAlias]
  [rest : ast.AstDeclPathList]) : ast.AstDeclPathList
  (match alias
    [(Some _)
      (ast.ast-decl-path-list-prepend-builder-with-owner-and-provenance-id
        importer-path
        importer-decl-owner-id
        importer-path-id
        rest)]
    [(No) rest]))

(define (compiler-load-alias-module-list
  [importer-module-id : i64]
  [alias : ast.AstMaybeImportAlias]
  [rest : ast.AstDeclModuleList]) : ast.AstDeclModuleList
  (match alias
    [(Some _)
      (ast.ast-decl-module-list-prepend-builder-id importer-module-id rest)]
    [(No) rest]))

;; Imported module declarations switch the flattened declaration context; restore
;; the importer's source module before the alias marker and remaining decls.
(define (compiler-load-decls-after-import
  [kind : ast.AstImportKind]
  [import-path : String]
  [expected-module : ast.AstMaybeModuleName]
  [alias : ast.AstMaybeImportAlias]
  [span : ast.AstSourceSpan]
  [_importer-source-module : (& str)]
  [importer-source-module-id : i64]
  [source : (& ast.AstDeclList)]
  [imported-decls : (& ast.AstDeclList)]
  [rest : ast.AstDeclList]) : ast.AstDeclList
  (let
    [after-alias : ast.AstDeclList
      (compiler-load-alias-decl-list
        kind
        import-path
        expected-module
        alias
        span
        source
        rest)]
    (if (compiler-load-decl-list-has-module? imported-decls)
      (compiler-load-decl-list-prepend
        (& (ast.ast-decl-module-id importer-source-module-id))
        after-alias)
      after-alias)))

(define (compiler-load-paths-after-import
  [importer-path : String]
  [importer-path-id : i64]
  [importer-decl-owner-id : i64]
  [alias : ast.AstMaybeImportAlias]
  [imported-decls : (& ast.AstDeclList)]
  [rest : ast.AstDeclPathList]) : ast.AstDeclPathList
  (let
    [after-alias : ast.AstDeclPathList
      (compiler-load-alias-path-list
        (string.copy importer-path)
        importer-path-id
        importer-decl-owner-id
        alias
        rest)]
    (if (compiler-load-decl-list-has-module? imported-decls)
      (ast.ast-decl-path-list-prepend-builder-with-owner-and-provenance-id
        importer-path
        importer-decl-owner-id
        importer-path-id
        after-alias)
      after-alias)))

(define (compiler-load-modules-after-import
  [importer-module-id : i64]
  [alias : ast.AstMaybeImportAlias]
  [imported-decls : (& imported-decls ast.AstDeclList)]
  [rest : ast.AstDeclModuleList]) : ast.AstDeclModuleList
  (let
    [after-alias : ast.AstDeclModuleList
      (compiler-load-alias-module-list importer-module-id alias rest)]
    (if (compiler-load-decl-list-has-module? imported-decls)
      (ast.ast-decl-module-list-prepend-builder-id
        importer-module-id
        after-alias)
      after-alias)))

;; A declaration is "ordinary" exactly when it reaches the `[_ ...]` arm of
;; `compiler-load-decls-with-module-and-roots-cfg-root-with-pools-at-special-head`
;; below: it is not a module body, an import, or one of the four include forms.
;; Ordinary declarations are nearly all of a module's top level and contribute
;; one row to each of the three output lists without touching `seen`, so
;; `compiler-load-decls-with-module-and-roots-cfg-root-with-pools` folds a whole
;; run of them in a loop. Keep the six constructors here and that match's arms in
;; sync; the arm order below mirrors the arm order there so they cannot drift.
(define (compiler-load-decl-ordinary? [decl : (& ast.AstDecl)]) : bool
  (match decl
    [(or (ModuleBody _ _) (Import _ _) (IncludeStr _ _) (IncludeStrComptime _ _)
         (IncludeStrLzss _ _) (IncludeBin _ _))
      false]
    [_ true]))

;; Length of the maximal run of ordinary declarations starting at the head of
;; `decls`, i.e. the number of leading declarations the walk can fold without
;; recursing. Zero means the head is special (or the list is empty) and the
;; declaration walk takes its per-kind match.
(define (compiler-load-decl-ordinary-run-length
  [decls : (& decls ast.AstDeclList)]) : i64
  (let
    [len : i64 decls.len]
    [offset : i64 decls.offset]
    [slots : (__tl_dyn-array ast.AstDecl) decls.slots]
    [count : i64 0]
    [scanning : bool true]
    (while scanning
      (if (>= count len)
        (set! scanning false)
        (if (compiler-load-decl-ordinary?
          (& (array-ref slots (+ offset count))))
          (+= count 1)
          (set! scanning false))))
    count))

;; The declaration walk for a list whose head is NOT an ordinary declaration.
;; Every arm recurses through
;; `compiler-load-decls-with-module-and-roots-cfg-root-with-pools`, which folds
;; the ordinary run that follows before handing the next special declaration
;; back here, so this function is entered once per module body / import / include
;; rather than once per declaration. Its `[_ ...]` arm is therefore unreachable
;; from that entry point; it is kept as the exhaustive fallback for `AstDecl` and
;; as the fail-safe if `compiler-load-decl-ordinary?` ever drifts from the arms
;; above it.
(define (compiler-load-decls-with-module-and-roots-cfg-root-with-pools-at-special-head
  [traversal : CompilerLoadTraversalContext]
  [decls : (& ast.AstDeclList)]
  [importer-path : String]
  [importer-module : String]
  [importer-module-id : i64]
  [importer-source-module : (& str)]
  [importer-source-module-id : i64]
  [seen : sym_i64_env.SymI64Env]
  [stdlib-roots : (& svec.Vec)]
  [import-root : String]
  [cfgs : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]) : ResultCompilerLoadWithPaths
  (match (ast.ast-decl-list-step decls)
    [(Nil)
      (Ok
        (ast.ast-decl-list-new)
        (ast.ast-decl-path-list-new)
        (ast.ast-decl-module-list-new)
        seen)]
    [(Cons decl rest)
      (let
        [rest : ast.AstDeclList rest]
        (match (& decl)
          [(ModuleBody target-module-id body-box)
            (let
              [target-module : String (ci.intern-str target-module-id)]
              ;; Copy the list without cloning nested bodies or losing origins.
              [body : ast.AstDeclList
                (compiler-load-decl-list-append
                  body-box
                  (& (ast.ast-decl-list-new)))]
              (if (or
                (compiler-load-decl-list-has-module-id?
                  (& body)
                  target-module-id)
                (compiler-load-decl-list-has-module-id?
                  (& rest)
                  target-module-id))
                (Err
                  (compiler-load-duplicate-module-diagnostic
                    (string.copy importer-path)))
                (match (compiler-load-decls-with-module-and-roots-cfg-root-with-pools
                  (CompilerLoadTraversalContext
                    traversal.load-state
                    traversal.importer-path-id
                    target-module-id
                    traversal.importer-scan-decls)
                  body
                  (string.copy importer-path)
                  (string.copy target-module)
                  target-module-id
                  (& target-module)
                  target-module-id
                  seen
                  stdlib-roots
                  (string.copy import-root)
                  cfgs
                  pools)
                  [(Ok body-decls body-paths body-modules body-seen)
                    (match (compiler-load-decls-with-module-and-roots-cfg-root-with-pools
                      (ast.ast-place-shared-view traversal)
                      rest
                      (string.copy importer-path)
                      importer-module
                      importer-module-id
                      importer-source-module
                      importer-source-module-id
                      body-seen
                      stdlib-roots
                      import-root
                      cfgs
                      pools)
                      [(Ok rest-decls rest-paths rest-modules rest-seen)
                        (Ok
                          (compiler-load-decl-list-prepend
                            (& (ast.ast-decl-module-id target-module-id))
                            (compiler-load-decl-list-append-onto
                              (& body-decls)
                              (&
                                (compiler-load-decl-list-prepend
                                  (&
                                    (ast.ast-decl-module-id
                                      importer-source-module-id))
                                  rest-decls))))
                          (ast.ast-decl-path-list-prepend-builder-with-owner-and-provenance-id
                            (string.copy importer-path)
                            target-module-id
                            traversal.importer-path-id
                            (compiler-load-decl-path-list-append-onto
                              (& body-paths)
                              (ast.ast-decl-path-list-prepend-builder-with-owner-and-provenance-id
                                importer-path
                                traversal.importer-decl-owner-id
                                traversal.importer-path-id
                                rest-paths)))
                          (ast.ast-decl-module-list-prepend-builder-id
                            target-module-id
                            (compiler-load-decl-module-list-append-onto
                              (& body-modules)
                              (&
                                (ast.ast-decl-module-list-prepend-builder-id
                                  importer-source-module-id
                                  rest-modules))))
                          rest-seen)]
                      [(Err diag) (Err diag)])]
                  [(Err diag) (Err diag)])))]
          [(Import decl-meta (Spec kind import-path expected-module alias span))
            (if (compiler-load-macro-import-kind? kind)
              (match (compiler-load-decls-with-module-and-roots-cfg-root-with-pools
                (ast.ast-place-shared-view traversal)
                rest
                (string.copy importer-path)
                importer-module
                importer-module-id
                importer-source-module
                importer-source-module-id
                seen
                stdlib-roots
                import-root
                cfgs
                pools)
                [(Ok rest-decls rest-paths rest-modules rest-seen)
                  (Ok
                    (compiler-load-decl-list-prepend-from-source
                      (& decl)
                      decls
                      rest-decls)
                    (ast.ast-decl-path-list-prepend-builder-with-owner-and-provenance-id
                      (string.copy importer-path)
                      traversal.importer-decl-owner-id
                      traversal.importer-path-id
                      rest-paths)
                    (ast.ast-decl-module-list-prepend-builder-id
                      importer-source-module-id
                      rest-modules)
                    rest-seen)]
                [(Err diag) (Err diag)])
              (match (compiler-load-resolved-import-beside-importer
                (compiler-load-resolve-import-spec-with-tli-and-roots-classified
                  (array-ref traversal.load-state.tli-catalog-ptr 0)
                  (owned_view.compiler-owned-shared-view importer-path)
                  (owned_view.compiler-owned-shared-view import-root)
                  kind
                  (string.copy import-path)
                  expected-module
                  alias
                  stdlib-roots)
                (& importer-path)
                (& import-root)
                stdlib-roots)
                [(Ok import)
                  (let
                    [resolved : String import.resolved]
                    [kind : ast.AstImportKind import.kind]
                    [import-path : String import.module-name]
                    [expected-module : ast.AstMaybeModuleName
                      import.expected-module]
                    [alias : ast.AstMaybeImportAlias import.alias]
                    [resolved-id : i64 (compiler-load-source-path-id resolved)]
                    [tli-hit : bool
                      (compiler-load-session-state-tli-has-module?
                        (& traversal.load-state)
                        (& import-path))]
                    ;; Skipping an already loaded module saves nothing.
                    [preload-candidate : bool
                      (and
                        (not tli-hit)
                        (not
                          (compiler-load-expected-module-seen?
                            seen
                            expected-module))
                        (compiler-load-session-state-lazy-import-preload-candidate?
                          (& traversal.load-state)
                          (& (string.copy importer-path))
                          kind
                          alias))]
                    [preload-demand : CompilerLoadLazyAliasDemand
                      (compiler-load-session-state-lazy-import-preload-demand
                        (& traversal.load-state)
                        preload-candidate
                        alias
                        (& traversal.importer-scan-decls)
                        pools)]
                    [preload-summary-needed : bool
                      (and
                        preload-candidate
                        (not
                          (or preload-demand.qualified preload-demand.unknown)))]
                    [_preload-summary : unit
                      (if preload-summary-needed
                        (compiler-load-lazy-import-preload-summary-with-state-and-pools
                          (& traversal.load-state)
                          (& (string.copy resolved))
                          resolved-id
                          stdlib-roots
                          expected-module
                          (& (string.copy import-root))
                          cfgs
                          pools)
                        unit)]
                    [preload-skip : bool
                      (if preload-summary-needed
                        (compiler-load-lazy-import-skip-with-state?
                          (& traversal.load-state)
                          (& (string.copy importer-path))
                          kind
                          (& (string.copy resolved))
                          resolved-id
                          expected-module
                          alias
                          (& traversal.importer-scan-decls)
                          pools
                          preload-demand
                          stdlib-roots)
                        false)]
                    [partial-mark : i64
                      (compiler-load-session-state-partial-count
                        (& traversal.load-state))]
                    (match (compiler-load-session-state-partial-imported-here
                      (& traversal.load-state)
                      partial-mark
                      (& importer-path)
                      span
                      (if preload-skip
                        (ResultCompilerLoadWithPaths.Ok
                          (ast.ast-decl-list-new)
                          (ast.ast-decl-path-list-new)
                          (ast.ast-decl-module-list-new)
                          seen)
                        (if tli-hit
                          (compiler-load-session-state-tli-hydrate-module!
                            (& traversal.load-state)
                            (& import-path)
                            seen
                            stdlib-roots
                            cfgs
                            pools)
                          (compiler-load-file-with-paths-and-roots-expect-cfg-root-import-with-state-and-pools
                            (owned_view.compiler-owned-shared-view
                              traversal.load-state)
                            (& (string.copy resolved))
                            resolved-id
                            seen
                            stdlib-roots
                            kind
                            (string.copy import-path)
                            expected-module
                            (& (string.copy import-root))
                            cfgs
                            pools
                            (string.copy importer-source-module)
                            importer-source-module-id))))
                      [(Ok
                          imported-decls
                          imported-paths
                          imported-modules
                          import-seen)
                        (let
                          [lazy-skip : bool preload-skip]
                          [after-import-seen : sym_i64_env.SymI64Env
                            (if lazy-skip
                              seen
                              import-seen)]
                          [validated-module : ast.AstMaybeModuleName
                            (if tli-hit
                              expected-module
                              (compiler-load-after-import-expected-module
                                (& traversal.load-state)
                                resolved-id
                                kind
                                expected-module
                                alias
                                (& imported-decls)))]
                          (when
                            (not
                              (or
                                (compiler-load-expected-module-seen?
                                  seen
                                  validated-module)
                                (compiler-load-selected-item-present-or-pending?
                                  kind
                                  validated-module
                                  (& imported-decls))
                                ;; A failed import may have dropped it.
                                (>
                                  (compiler-load-session-state-partial-count
                                    (& traversal.load-state))
                                  0)))
                            (return
                              (Err
                                (box
                                  (cdiag.compiler-diagnostic-load
                                    SelectedItem
                                    (cdiag.compiler-diagnostic-from-ast-span
                                      importer-path
                                      (ast.clone-ast-source-span span)
                                      (compiler-load-missing-selected-item-message
                                        import-path
                                        kind)))))))
                          (match (compiler-load-decls-with-module-and-roots-cfg-root-with-pools
                            (ast.ast-place-shared-view traversal)
                            rest
                            (owned_view.compiler-owned-shared-view
                              importer-path)
                            importer-module
                            importer-module-id
                            importer-source-module
                            importer-source-module-id
                            after-import-seen
                            stdlib-roots
                            import-root
                            cfgs
                            pools)
                            [(Ok rest-decls rest-paths rest-modules rest-seen)
                              (let
                                [after-import-expected : ast.AstMaybeModuleName
                                  validated-module]
                                [after-import-alias : ast.AstMaybeImportAlias
                                  (compiler-load-after-import-alias
                                    (& traversal.load-state)
                                    resolved-id
                                    kind
                                    expected-module
                                    alias
                                    (& imported-decls))]
                                (if lazy-skip
                                  (begin
                                    (compiler-load-session-state-lazy-import-record-skip!
                                      (& traversal.load-state))
                                    (Ok
                                      (compiler-load-decls-after-import
                                        kind
                                        resolved
                                        after-import-expected
                                        after-import-alias
                                        (ast.clone-ast-source-span span)
                                        importer-source-module
                                        importer-source-module-id
                                        decls
                                        (& (ast.ast-decl-list-new))
                                        rest-decls)
                                      (compiler-load-paths-after-import
                                        importer-path
                                        traversal.importer-path-id
                                        traversal.importer-decl-owner-id
                                        after-import-alias
                                        (& (ast.ast-decl-list-new))
                                        rest-paths)
                                      (let
                                        [bound-7 (ast.ast-decl-list-new)]
                                        (compiler-load-modules-after-import
                                          importer-source-module-id
                                          after-import-alias
                                          bound-7
                                          rest-modules))
                                      rest-seen))
                                  (let
                                    [after-decls : ast.AstDeclList
                                      (compiler-load-decls-after-import
                                        kind
                                        resolved
                                        after-import-expected
                                        after-import-alias
                                        (ast.clone-ast-source-span span)
                                        importer-source-module
                                        importer-source-module-id
                                        decls
                                        (& imported-decls)
                                        rest-decls)]
                                    [after-paths : ast.AstDeclPathList
                                      (compiler-load-paths-after-import
                                        importer-path
                                        traversal.importer-path-id
                                        traversal.importer-decl-owner-id
                                        after-import-alias
                                        (& imported-decls)
                                        rest-paths)]
                                    [after-modules : ast.AstDeclModuleList
                                      (compiler-load-modules-after-import
                                        importer-source-module-id
                                        after-import-alias
                                        imported-decls
                                        rest-modules)]
                                    (Ok
                                      (compiler-load-decl-list-append-onto
                                        (& imported-decls)
                                        (& after-decls))
                                      (compiler-load-decl-path-list-append-onto
                                        (& imported-paths)
                                        after-paths)
                                      (compiler-load-decl-module-list-append-onto
                                        (& imported-modules)
                                        (& after-modules))
                                      rest-seen))))]
                            [(Err diag) (Err diag)]))]
                      [(Err diag)
                        (if (compiler-load-session-state-partial-report-missing-import?
                          (& traversal.load-state)
                          tli-hit
                          (& importer-path)
                          (ast.clone-ast-source-span span)
                          (& resolved))
                          (compiler-load-decls-with-module-and-roots-cfg-root-with-pools
                            traversal
                            rest
                            (string.copy importer-path)
                            importer-module
                            importer-module-id
                            importer-source-module
                            importer-source-module-id
                            seen
                            stdlib-roots
                            import-root
                            cfgs
                            pools)
                          (let
                            [origin : cdiag.CompilerDiagnostic
                              (cdiag.compiler-diagnostic-from-ast-span
                                importer-path
                                (ast.clone-ast-source-span span)
                                "")]
                            (Err
                              (box
                                (cdiag.compiler-diagnostic-with-secondary
                                  (__tl-box-place diag)
                                  (cdiag.compiler-diagnostic-primary-span
                                    (& origin))
                                  (cdiag.CompilerDiagnosticSomeString
                                    "imported here"))))))]))]
                [(ManifestError diag)
                  (Err
                    (box
                      (cdiag.compiler-diagnostic-with-secondary-if-new
                        (__tl-box-place diag)
                        (&
                          (cdiag.CompilerDiagnosticSpan
                            (string.copy (& importer-path))
                            (ast.ast-source-span-start-line
                              (ast.clone-ast-source-span span))
                            (ast.ast-source-span-start-col
                              (ast.clone-ast-source-span span))
                            (ast.ast-source-span-end-line
                              (ast.clone-ast-source-span span))
                            (ast.ast-source-span-end-col
                              (ast.clone-ast-source-span span))))
                        (& (cdiag.CompilerDiagnosticSomeString "imported here")))))]
                [(Err message)
                  (compiler-load-session-state-partial-report-import!
                    (& traversal.load-state)
                    (& importer-path)
                    (ast.clone-ast-source-span span)
                    ImportResolution
                    message)
                  (compiler-load-decls-with-module-and-roots-cfg-root-with-pools
                    traversal
                    rest
                    (string.copy importer-path)
                    importer-module
                    importer-module-id
                    importer-source-module
                    importer-source-module-id
                    seen
                    stdlib-roots
                    import-root
                    cfgs
                    pools)]))]
          [(IncludeStr name include-path)
            (let
              [expanded
                (try
                  (compiler-load-expand-include-with-pools
                    RuntimeString
                    decls
                    (string.copy importer-path)
                    (string.copy include-path)
                    name
                    stdlib-roots
                    pools))]
              (compiler-load-prepend-include
                RuntimeString
                (& expanded)
                decls
                (string.copy importer-path)
                traversal.importer-decl-owner-id
                traversal.importer-path-id
                importer-source-module-id
                (compiler-load-decls-with-module-and-roots-cfg-root-with-pools
                  traversal
                  rest
                  (string.copy importer-path)
                  importer-module
                  importer-module-id
                  (& (string.copy importer-source-module))
                  importer-source-module-id
                  seen
                  stdlib-roots
                  (string.copy import-root)
                  cfgs
                  pools)))]
          [(IncludeStrComptime name include-path)
            (let
              [expanded
                (try
                  (compiler-load-expand-include-with-pools
                    ComptimeString
                    decls
                    (string.copy importer-path)
                    (string.copy include-path)
                    name
                    stdlib-roots
                    pools))]
              (compiler-load-prepend-include
                ComptimeString
                (& expanded)
                decls
                (string.copy importer-path)
                traversal.importer-decl-owner-id
                traversal.importer-path-id
                importer-source-module-id
                (compiler-load-decls-with-module-and-roots-cfg-root-with-pools
                  traversal
                  rest
                  (string.copy importer-path)
                  importer-module
                  importer-module-id
                  (& (string.copy importer-source-module))
                  importer-source-module-id
                  seen
                  stdlib-roots
                  (string.copy import-root)
                  cfgs
                  pools)))]
          [(IncludeStrLzss name include-path)
            (let
              [expanded
                (try
                  (compiler-load-expand-include-with-pools
                    LzssString
                    decls
                    (string.copy importer-path)
                    (string.copy include-path)
                    name
                    stdlib-roots
                    pools))]
              (compiler-load-prepend-include
                LzssString
                (& expanded)
                decls
                (string.copy importer-path)
                traversal.importer-decl-owner-id
                traversal.importer-path-id
                importer-source-module-id
                (compiler-load-decls-with-module-and-roots-cfg-root-with-pools
                  traversal
                  rest
                  (string.copy importer-path)
                  importer-module
                  importer-module-id
                  (& (string.copy importer-source-module))
                  importer-source-module-id
                  seen
                  stdlib-roots
                  (string.copy import-root)
                  cfgs
                  pools)))]
          [(IncludeBin name include-path)
            (let
              [expanded
                (try
                  (compiler-load-expand-include-with-pools
                    Binary
                    decls
                    (string.copy importer-path)
                    (string.copy include-path)
                    name
                    stdlib-roots
                    pools))]
              (compiler-load-prepend-include
                Binary
                (& expanded)
                decls
                (string.copy importer-path)
                traversal.importer-decl-owner-id
                traversal.importer-path-id
                importer-source-module-id
                (compiler-load-decls-with-module-and-roots-cfg-root-with-pools
                  traversal
                  rest
                  (string.copy importer-path)
                  importer-module
                  importer-module-id
                  (& (string.copy importer-source-module))
                  importer-source-module-id
                  seen
                  stdlib-roots
                  (string.copy import-root)
                  cfgs
                  pools)))]
          [_
            (match (compiler-load-decls-with-module-and-roots-cfg-root-with-pools
              (ast.ast-place-shared-view traversal)
              rest
              (string.copy importer-path)
              importer-module
              importer-module-id
              (& (string.copy importer-source-module))
              importer-source-module-id
              seen
              stdlib-roots
              (string.copy import-root)
              cfgs
              pools)
              [(Ok rest-decls rest-paths rest-modules rest-seen)
                (Ok
                  (compiler-load-decl-list-prepend-from-source
                    (& decl)
                    decls
                    rest-decls)
                  (ast.ast-decl-path-list-prepend-builder-with-owner-and-provenance-id
                    (string.copy importer-path)
                    traversal.importer-decl-owner-id
                    traversal.importer-path-id
                    rest-paths)
                  (ast.ast-decl-module-list-prepend-builder-id
                    importer-source-module-id
                    rest-modules)
                  rest-seen)]
              [(Err diag) (Err diag)])]))]))

;; Entry point of the loader's declaration walk.
;;
;; Recursing once per declaration would make the walk's depth equal to the
;; module's top-level declaration count. The walked frame carries the per-arm
;; clones and the return temporaries of nine recursive call sites, so a module
;; with a few thousand top-level forms could exhaust the Windows stack reserve.
;; The list length is a module property, not a bound the loader controls, so the
;; walk iterates over the maximal run of ordinary declarations; only module
;; bodies, imports and includes still cost a frame.
;;
;; A declaration list is a flat slice, so the run needs no side table: the walk's
;; `decls` at run position `i` is exactly `ast-decl-list-step`'s `rest` applied
;; `i` times, i.e. the same storage at `offset + i`, and its head is the element
;; there. The run is folded back to front onto the result of the single recursive
;; call for the remainder, rebuilding each position's declaration and its list
;; view -- the `source` the origin sidecar attributes the flattened row to --
;; from that base. The prepends therefore run in exactly the order the unwinding
;; per-declaration recursion ran them, with the same arguments, so
;; `compiler-load-decl-list-prepend-from-source`'s alias records are registered
;; in the same order and the three lists come out identical.
;;
;; Do not carry the run in a `set!` cursor whose value is copied out through
;; `ast-place-shared-view` and stored for later: that copy is a raw read of the
;; local's address, which the backend reorders across the `set!`, so every stored
;; view observes the NEXT position and every flattened declaration is silently
;; attributed to the wrong source slot.
(define (compiler-load-decls-with-module-and-roots-cfg-root-with-pools
  [traversal : CompilerLoadTraversalContext]
  [decls : ast.AstDeclList]
  [importer-path : String]
  [importer-module : String]
  [importer-module-id : i64]
  [importer-source-module : (& str)]
  [importer-source-module-id : i64]
  [seen : sym_i64_env.SymI64Env]
  [stdlib-roots : (& svec.Vec)]
  [import-root : String]
  [cfgs : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]) : ResultCompilerLoadWithPaths
  (let
    [run-length : i64 (compiler-load-decl-ordinary-run-length decls)]
    (if (<= run-length 0)
      (compiler-load-decls-with-module-and-roots-cfg-root-with-pools-at-special-head
        traversal
        (& decls)
        importer-path
        importer-module
        importer-module-id
        importer-source-module
        importer-source-module-id
        seen
        stdlib-roots
        import-root
        cfgs
        pools)
      (let
        [base-offset : i64 decls.offset]
        [base-len : i64 decls.len]
        [base-prependable : bool decls.prependable]
        [base-slots : (__tl_dyn-array ast.AstDecl) decls.slots]
        (match (compiler-load-decls-with-module-and-roots-cfg-root-with-pools
          (ast.ast-place-shared-view traversal)
          (ast.AstDeclList
            (ast.ast-place-shared-view base-slots)
            (+ base-offset run-length)
            (- base-len run-length)
            false)
          (string.copy (& importer-path))
          importer-module
          importer-module-id
          (& (string.copy importer-source-module))
          importer-source-module-id
          seen
          stdlib-roots
          (string.copy (& import-root))
          cfgs
          pools)
          [(Ok rest-decls rest-paths rest-modules rest-seen)
            (let
              [out-decls : ast.AstDeclList rest-decls]
              [out-paths : ast.AstDeclPathList rest-paths]
              [out-modules : ast.AstDeclModuleList rest-modules]
              [fold : i64 (- run-length 1)]
              (while (>= fold 0)
                (set!
                  out-decls
                  (compiler-load-decl-list-prepend-from-source
                    (& (array-ref base-slots (+ base-offset fold)))
                    (&
                      (ast.AstDeclList
                        (ast.ast-place-shared-view base-slots)
                        (+ base-offset fold)
                        (- base-len fold)
                        (and (= fold 0) base-prependable)))
                    out-decls))
                (set!
                  out-paths
                  (ast.ast-decl-path-list-prepend-builder-with-owner-and-provenance-id
                    (string.copy (& importer-path))
                    traversal.importer-decl-owner-id
                    traversal.importer-path-id
                    out-paths))
                (set!
                  out-modules
                  (ast.ast-decl-module-list-prepend-builder-id
                    importer-source-module-id
                    out-modules))
                (-= fold 1))
              (Ok out-decls out-paths out-modules rest-seen))]
          [(Err diag) (Err diag)])))))

(define (compiler-load-program-with-paths-and-roots-expect-cfg
  [path : (& path str)]
  [program : ast.AstProgram]
  [seen : sym_i64_env.SymI64Env]
  [stdlib-roots : (& svec.Vec)]
  [expected-module : ast.AstMaybeModuleName]
  [cfgs : sym_i64_env.SymI64Env]
  [parse-identity : CompilerLoadParseIdentity]) : ResultCompilerLoadWithPaths
  (compiler-load-program-with-paths-and-roots-expect-cfg-root
    (& (string.copy path))
    program
    seen
    stdlib-roots
    expected-module
    (compiler-load-dirname path)
    cfgs
    parse-identity))

(define (compiler-load-program-with-paths-and-roots-expect-cfg-with-pools
  [load-state : CompilerLoadSessionState]
  [path : (& str)]
  [program : ast.AstProgram]
  [seen : sym_i64_env.SymI64Env]
  [stdlib-roots : (& svec.Vec)]
  [expected-module : ast.AstMaybeModuleName]
  [cfgs : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [parse-identity : CompilerLoadParseIdentity]) : ResultCompilerLoadWithPaths
  (compiler-load-program-with-paths-and-roots-expect-cfg-root-with-pools
    load-state
    (& (string.copy path))
    program
    seen
    stdlib-roots
    expected-module
    (compiler-load-dirname path)
    cfgs
    pools
    parse-identity))

(define (compiler-load-program-with-paths-and-roots-expect-cfg-root-with-pools
  [load-state : CompilerLoadSessionState]
  [path : (& str)]
  [program : ast.AstProgram]
  [seen : sym_i64_env.SymI64Env]
  [stdlib-roots : (& svec.Vec)]
  [expected-module : ast.AstMaybeModuleName]
  [import-root : String]
  [cfgs : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [parse-identity : CompilerLoadParseIdentity]) : ResultCompilerLoadWithPaths
  (compiler-load-program-with-paths-and-roots-expect-cfg-root-fallback-with-pools
    (& load-state)
    (& (string.copy path))
    program
    seen
    stdlib-roots
    expected-module
    false
    import-root
    cfgs
    pools
    (compiler-load-canonical-module-id-from-path path)
    parse-identity
    ""
    cbi.compiler-builtin-id-fix-empty))

(define (compiler-load-program-with-paths-and-roots-expect-cfg-root-fallback-with-pools
  [load-state : (& CompilerLoadSessionState)]
  [path : (& str)]
  [program : ast.AstProgram]
  [seen : sym_i64_env.SymI64Env]
  [stdlib-roots : (& svec.Vec)]
  [expected-module : ast.AstMaybeModuleName]
  [adopt-declared-module : bool]
  [import-root : String]
  [cfgs : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [module-id-fallback : String]
  [parse-identity : CompilerLoadParseIdentity]
  [source-module-fallback : String]
  [source-module-fallback-id : i64]) : ResultCompilerLoadWithPaths
  (let
    [entry-depth : i64 (array-ref load-state.surface-summary-load-depth 0)]
    [_ : unit
      (compiler-load-session-state-surface-summary-load-enter! load-state)]
    [source-path-id : i64 parse-identity.source-path-id]
    [module-fallback : CompilerLoadModuleFallback
      (compiler-load-module-fallback-from-roots
        path
        stdlib-roots
        module-id-fallback
        parse-identity.module-fallback-id)]
    [stdlib-source? : bool module-fallback.stdlib-source?]
    [module-id-fallback-id : i64 module-fallback.module-id]
    [module-id-fallback : String module-fallback.module]
    [source-path : String (ci.intern-str source-path-id)]
    [loaded : ResultCompilerLoadWithPaths
      (match program
        [(Program decls-box)
          (let
            [decls : ast.AstDeclList (deref decls-box)]
            [effective-source-module-fallback : String
              (if (> (string.string-length source-module-fallback) 0)
                (owned_view.compiler-owned-shared-view source-module-fallback)
                (if stdlib-source?
                  (owned_view.compiler-owned-shared-view module-id-fallback)
                  ""))]
            [source-module : String
              (compiler-load-decls-source-module-or
                (& decls)
                (string.copy effective-source-module-fallback))]
            [source-module-id : i64
              (if (compiler-load-decl-list-has-module? decls)
                (compiler-load-decls-source-module-id (& decls))
                (if (>
                  (string.string-length effective-source-module-fallback)
                  0)
                  (if (> (string.string-length source-module-fallback) 0)
                    source-module-fallback-id
                    module-id-fallback-id)
                  cbi.compiler-builtin-id-fix-empty))]
            [load-decls : ast.AstDeclList
              (compiler-load-contextual-moduleless-decls
                (ast.ast-place-shared-view decls)
                (& (string.copy source-module))
                source-module-id)]
            (compiler-load-entry-projection! load-state (& load-decls))
            (match (compiler-load-decls-module-id-with-fallback
              (string.copy source-path)
              (& decls)
              (string.copy module-id-fallback)
              module-id-fallback-id)
              [(Ok module-id module-name-id)
                (match (compiler-load-check-expected-module
                  (& (string.copy source-path))
                  (if adopt-declared-module
                    No
                    expected-module)
                  (string.copy module-id)
                  module-name-id)
                  [(Ok _ _)
                    (if (compiler-load-seen-module-contains?
                      seen
                      (& (string.copy module-id))
                      module-name-id)
                      (compiler-load-seen-module-with-paths
                        (& (string.copy source-path))
                        source-path-id
                        (& (string.copy module-id))
                        module-name-id
                        (& load-decls)
                        seen)
                      (match (compiler-load-check-dotted-import-aliases
                        (string.copy source-path)
                        (& load-decls)
                        (& (string.copy source-module)))
                        [(Ok)
                          ;; Replace a speculative lazy summary with the
                          ;; identity established by the actual load.
                          (compiler-load-session-state-surface-summary-remove-source!
                            load-state
                            source-path-id)
                          (compiler-load-session-state-record-surface-summary!
                            load-state
                            (&
                              (compiler-load-surface-summary-from-decls
                                (& (string.copy source-path))
                                source-path-id
                                (& (string.copy import-root))
                                module-name-id
                                source-module-id
                                (compiler-load-decl-list-has-module? decls)
                                (not
                                  (compiler-load-no-expected-module?
                                    expected-module))
                                (& load-decls))))
                          (compiler-load-decls-with-module-and-roots-cfg-root-with-pools
                            (CompilerLoadTraversalContext
                              (owned_view.compiler-owned-reference-shared-view
                                load-state)
                              source-path-id
                              parse-identity.decl-owner-id
                              (compiler-load-importer-scan-decls (& load-decls)))
                            load-decls
                            (string.copy source-path)
                            (string.copy module-id)
                            module-name-id
                            (& (string.copy source-module))
                            source-module-id
                            (compiler-load-seen-module-bind
                              seen
                              (& module-id)
                              module-name-id
                              source-path-id)
                            stdlib-roots
                            import-root
                            cfgs
                            pools)]
                        [(Err diag) (Err diag)]))]
                  [(Err diag) (Err diag)])]
              [(Err diag) (Err diag)]))])]
    (compiler-load-session-state-surface-summary-load-exit! load-state)
    (if (= entry-depth 0)
      (match (compiler-load-session-state-partial-load-exit load-state loaded)
        [(Ok decls paths modules loaded-seen)
          (let
            [_
              (try
                (compiler-load-check-unqualified-imports-in-pool
                  (& (ast.ast-expr-pool-cell-read pools.expr-pool))
                  source-path
                  (& decls)
                  paths
                  ImportCollisionsOnly))]
            (Ok decls paths modules loaded-seen))]
        [(Err diag) (Err diag)])
      loaded)))

(define (compiler-load-program-with-paths-and-roots-expect-cfg-root
  [path : (& str)]
  [program : ast.AstProgram]
  [seen : sym_i64_env.SymI64Env]
  [stdlib-roots : (& svec.Vec)]
  [expected-module : ast.AstMaybeModuleName]
  [import-root : String]
  [cfgs : sym_i64_env.SymI64Env]
  [parse-identity : CompilerLoadParseIdentity]) : ResultCompilerLoadWithPaths
  (let
    [pools : ast.AstNodePoolContext (ast.ast-node-pool-context-capture-active)]
    [result : ResultCompilerLoadWithPaths
      (compiler-load-program-with-paths-and-roots-expect-cfg-root-with-pools
        (compiler-load-active-session-state-shared-view)
        (& (string.copy path))
        program
        seen
        stdlib-roots
        expected-module
        import-root
        cfgs
        pools
        parse-identity)]
    (unsafe
      (ast.ast-node-pool-context-install! pools))
    result))

(define (compiler-load-source-with-paths
  [path : (& str)]
  [source : (& str)]
  [seen : sym_i64_env.SymI64Env]) : ResultCompilerLoadWithPaths
  (compiler-load-source-with-paths-and-roots path source seen (& (svec.new))))

(define (compiler-load-source-with-paths-and-roots
  [path : (& str)]
  [source : (& str)]
  [seen : sym_i64_env.SymI64Env]
  [stdlib-roots : (& svec.Vec)]) : ResultCompilerLoadWithPaths
  (compiler-load-source-with-paths-and-roots-expect
    (& (string.copy path))
    source
    seen
    stdlib-roots
    No))

(define (compiler-load-source-with-paths-and-roots-cfg
  [path : (& str)]
  [source : (& str)]
  [seen : sym_i64_env.SymI64Env]
  [stdlib-roots : (& svec.Vec)]
  [cfgs : sym_i64_env.SymI64Env]) : ResultCompilerLoadWithPaths
  (compiler-load-source-with-paths-and-roots-expect-cfg
    path
    source
    seen
    stdlib-roots
    No
    cfgs))

(define (compiler-load-source-with-paths-and-roots-expect
  [path : (& str)]
  [source : (& str)]
  [seen : sym_i64_env.SymI64Env]
  [stdlib-roots : (& svec.Vec)]
  [expected-module : ast.AstMaybeModuleName]) : ResultCompilerLoadWithPaths
  (compiler-load-source-with-paths-and-roots-expect-cfg
    path
    source
    seen
    stdlib-roots
    expected-module
    (parser.compiler-cfg-empty)))

;; Diagnostic parsing places persistent AST payloads in the selected node pool.
(define (compiler-load-parse-source-diagnostic-escaping
  [path : String]
  [source : (& str)]
  [cfgs : sym_i64_env.SymI64Env]) : parser.ResultAstProgramDiagnostic
  (parser.parse-ast-source-diagnostic-with-cfg path source cfgs))

(define (compiler-load-parse-source-diagnostic-escaping-with-pools
  [path : String]
  [source : (& str)]
  [cfgs : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]) : parser.ResultAstProgramDiagnostic
  (parser.parse-ast-source-diagnostic-with-cfg-and-pools path source cfgs pools))

(define (compiler-load-parse-file-diagnostic-escaping
  [path : String]
  [cfgs : sym_i64_env.SymI64Env]) : parser.ResultAstProgramDiagnostic
  (let
    [pools : ast.AstNodePoolContext (ast.ast-node-pool-context-capture-active)]
    [result : parser.ResultAstProgramDiagnostic
      (compiler-load-parse-file-diagnostic-detached-with-pools
        (& (compiler-load-active-session-state-shared-view))
        path
        cfgs
        pools)]
    ;; Serial package loading reads the compatibility pools after this boundary.
    ;; Publish the appended nodes before traversing imports.
    (unsafe
      (ast.ast-node-pool-context-install! pools))
    result))

(define (compiler-load-parse-file-diagnostic-escaping-with-pools
  [load-state : (& CompilerLoadSessionState)]
  [path : String]
  [cfgs : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]) : parser.ResultAstProgramDiagnostic
  (match (compiler-load-session-state-try-read-source-text load-state (& path))
    [(OkIoString source)
      (compiler-load-parse-source-diagnostic-escaping-with-pools
        path
        (& source)
        cfgs
        pools)]
    [(ErrIoString _) (Err (compiler-load-source-read-diagnostic (& path)))]))

;; The pool owns the AST as it is built. Release the source and parser
;; temporaries on either exit, rolling back all appended rows on failure.
(define (compiler-load-parse-file-diagnostic-detached-with-pools
  [load-state : (& CompilerLoadSessionState)]
  [path : String]
  [cfgs : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]) : parser.ResultAstProgramDiagnostic
  (let
    [caller-arena : i64 (arena.tl_arena_current)]
    [scratch-root : i64 (arena.tl_arena_make)]
    [_use-scratch : unit
      (unsafe
        (arena.tl_arena_set scratch-root))]
    [origin-storage : i64
      (parser.compiler-parse-origin-storage
        (parser.compiler-parse-control-from-cfg cfgs))]
    [origin-mark : parser.CompilerParseOriginCheckpoint
      (parser.compiler-parse-origin-checkpoint origin-storage)]
    [records-start : i64 (reader.sp-node-pool-len)]
    [parsed : parser.ResultAstProgramDiagnostic
      (compiler-load-parse-file-diagnostic-escaping-with-pools
        load-state
        path
        cfgs
        pools)]
    (match parsed
      [(Ok program)
        (unsafe
          (arena.tl_arena_set caller-arena))
        (let
          [out : parser.ResultAstProgramDiagnostic (Ok program)]
          (unsafe
            (arena.tl_arena_destroy scratch-root))
          out)]
      [(Err diag)
        (let
          [_restore-caller : unit
            (unsafe
              (arena.tl_arena_set caller-arena))]
          [stable-diag : (Box cdiag.CompilerDiagnostic)
            (box (cdiag.compiler-diagnostic-copy (deref diag)))]
          [out : parser.ResultAstProgramDiagnostic (Err stable-diag)]
          (parser.compiler-parse-origin-rollback! origin-storage origin-mark)
          (reader.sp-node-pool-truncate! records-start)
          (unsafe
            (arena.tl_arena_destroy scratch-root))
          out)])))

(defenum ResultCompilerLoadVerifiedParse
  (:must-use)
  (OkVerified ast.AstProgram bool)
  (Err (Box cdiag.CompilerDiagnostic)))

;; Single-read parse and embedded-stdlib verification for an unconfigured local
;; `stdlib/<suffix>` disk file (#11186). Checking the exact bytes handed to the
;; parser prevents TOCTOU swaps, active-overlay divergence, and `--cfg test`
;; inline-test injection without promoting sibling files in the directory.
(define (compiler-load-parse-verified-file-diagnostic-detached-with-pools
  [load-state : (& CompilerLoadSessionState)]
  [path : String]
  [suffix : (& str)]
  [cfgs : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]) : ResultCompilerLoadVerifiedParse
  (let
    [caller-arena : i64 (arena.tl_arena_current)]
    [scratch-root : i64 (arena.tl_arena_make)]
    [_use-scratch : unit
      (unsafe
        (arena.tl_arena_set scratch-root))]
    [origin-storage : i64
      (parser.compiler-parse-origin-storage
        (parser.compiler-parse-control-from-cfg cfgs))]
    [origin-mark : parser.CompilerParseOriginCheckpoint
      (parser.compiler-parse-origin-checkpoint origin-storage)]
    [records-start : i64 (reader.sp-node-pool-len)]
    [verified? : bool false]
    [parsed : parser.ResultAstProgramDiagnostic
      (match (compiler-load-session-state-try-read-source-text
        load-state
        (& path))
        [(OkIoString source)
          (match (compiler-load-verified-embedded-source-for-cfg
            load-state
            suffix
            (& source)
            cfgs)
            [(CompilerEmbeddedStdlibSomeSource trusted-source)
              (set! verified? true)
              (compiler-load-parse-source-diagnostic-escaping-with-pools
                path
                (& trusted-source)
                cfgs
                pools)]
            [(CompilerEmbeddedStdlibNoSource)
              (compiler-load-parse-source-diagnostic-escaping-with-pools
                path
                (& source)
                cfgs
                pools)])]
        [(ErrIoString _) (Err (compiler-load-source-read-diagnostic (& path)))])]
    (match parsed
      [(Ok program)
        (unsafe
          (arena.tl_arena_set caller-arena))
        (let
          [out : ResultCompilerLoadVerifiedParse (OkVerified program verified?)]
          (unsafe
            (arena.tl_arena_destroy scratch-root))
          out)]
      [(Err diag)
        (let
          [_restore-caller : unit
            (unsafe
              (arena.tl_arena_set caller-arena))]
          [stable-diag : (Box cdiag.CompilerDiagnostic)
            (box (cdiag.compiler-diagnostic-copy (deref diag)))]
          [out : ResultCompilerLoadVerifiedParse (Err stable-diag)]
          (parser.compiler-parse-origin-rollback! origin-storage origin-mark)
          (reader.sp-node-pool-truncate! records-start)
          (unsafe
            (arena.tl_arena_destroy scratch-root))
          out)])))

(define (compiler-load-parse-verified-file-diagnostic-escaping
  [path : String]
  [suffix : (& str)]
  [cfgs : sym_i64_env.SymI64Env]) : ResultCompilerLoadVerifiedParse
  (let
    [pools : ast.AstNodePoolContext (ast.ast-node-pool-context-capture-active)]
    [result : ResultCompilerLoadVerifiedParse
      (compiler-load-parse-verified-file-diagnostic-detached-with-pools
        (& (compiler-load-serial-test-session-state))
        path
        suffix
        cfgs
        pools)]
    (unsafe
      (ast.ast-node-pool-context-install! pools))
    result))

(define (compiler-load-cache-program-result
  [key : CompilerLoadProgramCacheKey]
  [result : (& parser.ResultAstProgramDiagnostic)]) : parser.ResultAstProgramDiagnostic
  (let
    [program (try (owned_view.compiler-owned-reference-shared-view result))]
    (if (compiler-load-program-cache-store key (& program))
      (compiler-load-session-note-persistent!)
      unit)
    (Ok program)))

(define (compiler-load-cache-program-result-with-pools
  [load-state : (& CompilerLoadSessionState)]
  [key : CompilerLoadProgramCacheKey]
  [result : (& parser.ResultAstProgramDiagnostic)]
  [pools : ast.AstNodePoolContext]) : parser.ResultAstProgramDiagnostic
  (let
    [program (try (owned_view.compiler-owned-reference-shared-view result))]
    (if (compiler-load-session-state-program-cache-store
      load-state
      key
      (& program))
      (compiler-load-session-state-note-persistent-with-pools! load-state pools)
      unit)
    (Ok program)))

;; Carry target-arena-owned cache inputs across `in-arena`'s restoration. Cache
;; table growth and persistent-floor bookkeeping deliberately remain in the
;; caller's arena, matching the former raw switch/restore protocol exactly.
(defstruct CompilerLoadPersistentProgramResult
  (key CompilerLoadProgramCacheKey)
  (result parser.ResultAstProgramDiagnostic))

(define (compiler-load-parse-file-diagnostic-cache-miss
  [key : CompilerLoadProgramCacheKey]
  [path : String]
  [cfgs : sym_i64_env.SymI64Env]) : parser.ResultAstProgramDiagnostic
  (if (compiler-load-program-cache-can-store key)
    (let
      [persistent : CompilerLoadPersistentProgramResult
        (in-arena
          (unsafe
            (arena.from-raw-handle ast.node-pool-base-arena))
          (CompilerLoadPersistentProgramResult
            (compiler-load-program-cache-key-copy key)
            (compiler-load-parse-file-diagnostic-escaping path cfgs)))]
      (match persistent
        [(CompilerLoadPersistentProgramResult persistent-key parsed)
          (compiler-load-cache-program-result persistent-key (& parsed))]))
    (compiler-load-parse-file-diagnostic-escaping path cfgs)))

(define (compiler-load-parse-file-diagnostic-cache-miss-with-pools
  [load-state : (& CompilerLoadSessionState)]
  [key : CompilerLoadProgramCacheKey]
  [path : String]
  [cfgs : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]) : parser.ResultAstProgramDiagnostic
  (if (compiler-load-session-state-program-cache-can-store load-state key)
    (let
      [persistent : CompilerLoadPersistentProgramResult
        (in-arena
          (unsafe
            (arena.from-raw-handle (ast.ast-node-pool-context-base-arena pools)))
          (CompilerLoadPersistentProgramResult
            (compiler-load-program-cache-key-copy key)
            (compiler-load-parse-file-diagnostic-escaping-with-pools
              load-state
              path
              cfgs
              pools)))]
      (match persistent
        [(CompilerLoadPersistentProgramResult persistent-key parsed)
          (compiler-load-cache-program-result-with-pools
            load-state
            persistent-key
            (& parsed)
            pools)]))
    (compiler-load-parse-file-diagnostic-escaping-with-pools
      load-state
      path
      cfgs
      pools)))

(define (compiler-load-ast-program-result-ok?
  [result : (& result parser.ResultAstProgramDiagnostic)]) : bool
  (match result
    [(Ok _) true]
    [(Err _) false]))

(define (compiler-load-parse-file-diagnostic-cache-miss-local
  [key : CompilerLoadProgramCacheKey]
  [path : String]
  [cfgs : sym_i64_env.SymI64Env]) : parser.ResultAstProgramDiagnostic
  (if (compiler-load-program-cache-can-store key)
    (let
      [start-nodes : i64 (ast.ast-node-pool-len)]
      [cold : parser.ResultAstProgramDiagnostic
        (compiler-load-parse-file-diagnostic-escaping (string.copy path) cfgs)]
      [node-delta : i64 (- (ast.ast-node-pool-len) start-nodes)]
      (if (and
        (compiler-load-ast-program-result-ok? cold)
        (<= node-delta compiler-load-local-program-cache-node-limit))
        (compiler-load-parse-file-diagnostic-cache-miss key path cfgs)
        cold))
    (compiler-load-parse-file-diagnostic-escaping path cfgs)))

(define (compiler-load-parse-file-diagnostic-cache-miss-local-with-pools
  [load-state : (& CompilerLoadSessionState)]
  [key : CompilerLoadProgramCacheKey]
  [path : String]
  [cfgs : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]) : parser.ResultAstProgramDiagnostic
  (if (compiler-load-session-state-program-cache-can-store load-state key)
    (let
      [start-nodes : i64 (ast.ast-node-pool-context-expr-len pools)]
      [cold : parser.ResultAstProgramDiagnostic
        (compiler-load-parse-file-diagnostic-escaping-with-pools
          load-state
          (string.copy path)
          cfgs
          pools)]
      [node-delta : i64
        (- (ast.ast-node-pool-context-expr-len pools) start-nodes)]
      (if (and
        (compiler-load-ast-program-result-ok? cold)
        (<= node-delta compiler-load-local-program-cache-node-limit))
        (compiler-load-parse-file-diagnostic-cache-miss-with-pools
          load-state
          key
          path
          cfgs
          pools)
        cold))
    (compiler-load-parse-file-diagnostic-escaping-with-pools
      load-state
      path
      cfgs
      pools)))

(define (compiler-load-parse-file-diagnostic-admit-only
  [key : CompilerLoadProgramCacheKey]
  [path : String]
  [cfgs : sym_i64_env.SymI64Env]) : parser.ResultAstProgramDiagnostic
  (let
    [parsed : parser.ResultAstProgramDiagnostic
      (compiler-load-parse-file-diagnostic-escaping path cfgs)]
    (match (& parsed)
      [(Ok _)
        (compiler-load-program-admission-record-persistent key)
        unit]
      [(Err _) unit])
    parsed))

(define (compiler-load-parse-file-diagnostic-admit-only-with-pools
  [load-state : (& CompilerLoadSessionState)]
  [key : CompilerLoadProgramCacheKey]
  [path : String]
  [cfgs : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]) : parser.ResultAstProgramDiagnostic
  (let
    [parsed : parser.ResultAstProgramDiagnostic
      (compiler-load-parse-file-diagnostic-escaping-with-pools
        load-state
        path
        cfgs
        pools)]
    (match (& parsed)
      [(Ok _)
        (compiler-load-session-state-program-admission-record-persistent
          load-state
          key)
        unit]
      [(Err _) unit])
    parsed))

(define (compiler-load-parse-file-diagnostic-session-id
  [path : String]
  [source-path-id : i64]
  [stdlib-roots : (& svec.Vec)]
  [cfgs : sym_i64_env.SymI64Env]) : parser.ResultAstProgramDiagnostic
  ;; A source provider must see every read, so its checks bypass the cache.
  (if (and
    (compiler-load-session-cache-enabled?)
    (compiler-load-session-program-cache-enabled?)
    (not (compiler-load-session-source-provider-active?))
    (compiler-load-session-file-cacheable? (& (string.copy path)) stdlib-roots))
    (let
      [key : CompilerLoadProgramCacheKey
        (compiler-load-program-cache-key-id
          CompilerLoadProgramFile
          source-path-id
          cfgs)]
      (match (compiler-load-program-cache-lookup key)
        [(CompilerLoadProgramCacheHit program)
          (compiler-load-program-cache-note-hit!)
          (Ok program)]
        [(CompilerLoadProgramCacheMiss)
          (let
            [immediate : bool
              (compiler-load-session-file-cache-immediate?
                (& (string.copy path))
                stdlib-roots)]
            (compiler-load-program-cache-note-miss!)
            (if (or immediate (compiler-load-program-admission-contains? key))
              (if immediate
                (compiler-load-parse-file-diagnostic-cache-miss key path cfgs)
                (compiler-load-parse-file-diagnostic-cache-miss-local
                  key
                  path
                  cfgs))
              (compiler-load-parse-file-diagnostic-admit-only key path cfgs)))]))
    (compiler-load-parse-file-diagnostic-escaping path cfgs)))

(define (compiler-load-parse-file-diagnostic-session-id-with-pools
  [load-state : (& CompilerLoadSessionState)]
  [path : String]
  [source-path-id : i64]
  [stdlib-roots : (& svec.Vec)]
  [cfgs : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]) : parser.ResultAstProgramDiagnostic
  ;; A source provider must see every read, so its checks bypass the cache.
  (if (and
    (compiler-load-session-state-cache-enabled? load-state)
    (compiler-load-session-state-program-cache-enabled? load-state)
    (not (compiler-load-session-state-source-provider-active? load-state))
    (compiler-load-session-file-cacheable? (& (string.copy path)) stdlib-roots))
    (let
      [key : CompilerLoadProgramCacheKey
        (compiler-load-session-state-program-cache-key-id
          (owned_view.compiler-owned-reference-shared-view load-state)
          CompilerLoadProgramFile
          source-path-id
          cfgs)]
      (match (compiler-load-session-state-program-cache-lookup load-state key)
        [(CompilerLoadProgramCacheHit program)
          (compiler-load-session-state-program-cache-note-hit! load-state)
          (Ok program)]
        [(CompilerLoadProgramCacheMiss)
          (let
            [immediate : bool
              (compiler-load-session-file-cache-immediate?
                (& (string.copy path))
                stdlib-roots)]
            (compiler-load-session-state-program-cache-note-miss! load-state)
            (if (or
              immediate
              (compiler-load-session-state-program-admission-contains?
                load-state
                key))
              (if immediate
                (compiler-load-parse-file-diagnostic-cache-miss-with-pools
                  load-state
                  key
                  (string.copy path)
                  cfgs
                  pools)
                (compiler-load-parse-file-diagnostic-cache-miss-local-with-pools
                  load-state
                  key
                  (string.copy path)
                  cfgs
                  pools))
              (compiler-load-parse-file-diagnostic-admit-only-with-pools
                load-state
                key
                (string.copy path)
                cfgs
                pools)))]))
    (compiler-load-parse-file-diagnostic-detached-with-pools
      load-state
      path
      cfgs
      pools)))

(define (compiler-load-parse-embedded-source-diagnostic-cache-miss
  [key : CompilerLoadProgramCacheKey]
  [path : String]
  [source : (& str)]
  [cfgs : sym_i64_env.SymI64Env]) : parser.ResultAstProgramDiagnostic
  (if (compiler-load-program-cache-can-store key)
    (let
      [persistent : CompilerLoadPersistentProgramResult
        (in-arena
          (unsafe
            (arena.from-raw-handle ast.node-pool-base-arena))
          (CompilerLoadPersistentProgramResult
            (compiler-load-program-cache-key-copy key)
            (compiler-load-parse-source-diagnostic-escaping path source cfgs)))]
      (match persistent
        [(CompilerLoadPersistentProgramResult persistent-key parsed)
          (compiler-load-cache-program-result persistent-key (& parsed))]))
    (compiler-load-parse-source-diagnostic-escaping path source cfgs)))

(define (compiler-load-parse-embedded-source-diagnostic-cache-miss-with-pools
  [load-state : (& CompilerLoadSessionState)]
  [key : CompilerLoadProgramCacheKey]
  [path : String]
  [source : (& str)]
  [cfgs : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]) : parser.ResultAstProgramDiagnostic
  (if (compiler-load-session-state-program-cache-can-store load-state key)
    (let
      [persistent : CompilerLoadPersistentProgramResult
        (in-arena
          (unsafe
            (arena.from-raw-handle (ast.ast-node-pool-context-base-arena pools)))
          (CompilerLoadPersistentProgramResult
            (compiler-load-program-cache-key-copy key)
            (compiler-load-parse-source-diagnostic-escaping-with-pools
              path
              source
              cfgs
              pools)))]
      (match persistent
        [(CompilerLoadPersistentProgramResult persistent-key parsed)
          (compiler-load-cache-program-result-with-pools
            load-state
            persistent-key
            (& parsed)
            pools)]))
    (compiler-load-parse-source-diagnostic-escaping-with-pools
      path
      source
      cfgs
      pools)))

(define (compiler-load-parse-embedded-source-diagnostic-session-id
  [path : String]
  [source-path-id : i64]
  [source : (& str)]
  [cfgs : sym_i64_env.SymI64Env]) : parser.ResultAstProgramDiagnostic
  (compiler-load-session-note-embedded-stdlib-source!)
  (compiler-load-session-state-note-embedded-source!
    (& compiler-load-active-session-state)
    (& path)
    source)
  (if (and
    (compiler-load-session-cache-enabled?)
    (compiler-load-session-program-cache-enabled?)
    (not (compiler-load-session-source-provider-active?)))
    (let
      [key : CompilerLoadProgramCacheKey
        (compiler-load-program-cache-key-id
          CompilerLoadProgramEmbedded
          source-path-id
          cfgs)]
      (match (compiler-load-program-cache-lookup key)
        [(CompilerLoadProgramCacheHit program)
          (compiler-load-program-cache-note-hit!)
          (Ok program)]
        [(CompilerLoadProgramCacheMiss)
          (compiler-load-program-cache-note-miss!)
          (compiler-load-parse-embedded-source-diagnostic-cache-miss
            key
            (string.copy path)
            source
            cfgs)]))
    (compiler-load-parse-source-diagnostic-escaping path source cfgs)))

(define (compiler-load-parse-embedded-source-diagnostic-session-id-with-pools
  [load-state : (& CompilerLoadSessionState)]
  [path : String]
  [source-path-id : i64]
  [source : (& str)]
  [cfgs : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]) : parser.ResultAstProgramDiagnostic
  (compiler-load-session-state-note-embedded-stdlib-source! load-state)
  (compiler-load-session-state-note-embedded-source! load-state (& path) source)
  (if (and
    (compiler-load-session-state-cache-enabled? load-state)
    (compiler-load-session-state-program-cache-enabled? load-state)
    (not (compiler-load-session-state-source-provider-active? load-state)))
    (let
      [key : CompilerLoadProgramCacheKey
        (compiler-load-session-state-program-cache-key-id
          (owned_view.compiler-owned-reference-shared-view load-state)
          CompilerLoadProgramEmbedded
          source-path-id
          cfgs)]
      (match (compiler-load-session-state-program-cache-lookup load-state key)
        [(CompilerLoadProgramCacheHit program)
          (compiler-load-session-state-program-cache-note-hit! load-state)
          (Ok program)]
        [(CompilerLoadProgramCacheMiss)
          (compiler-load-session-state-program-cache-note-miss! load-state)
          (compiler-load-parse-embedded-source-diagnostic-cache-miss-with-pools
            load-state
            key
            path
            source
            cfgs
            pools)]))
    (compiler-load-parse-source-diagnostic-escaping-with-pools
      path
      source
      cfgs
      pools)))

(define (compiler-load-source-with-paths-and-roots-expect-cfg
  [path : (& str)]
  [source : (& str)]
  [seen : sym_i64_env.SymI64Env]
  [stdlib-roots : (& svec.Vec)]
  [expected-module : ast.AstMaybeModuleName]
  [cfgs : sym_i64_env.SymI64Env]) : ResultCompilerLoadWithPaths
  (let
    [fallback : String (compiler-load-canonical-module-id-from-path path)]
    [parse-identity : CompilerLoadParseIdentity
      (compiler-load-parse-identity
        (& (string.copy path))
        (& fallback)
        expected-module)]
    [program
      (try
        (compiler-load-parse-source-diagnostic-escaping
          (string.copy path)
          source
          cfgs))]
    (compiler-load-program-with-paths-and-roots-expect-cfg
      path
      program
      seen
      stdlib-roots
      expected-module
      cfgs
      parse-identity)))

(define (compiler-load-source-with-paths-and-roots-expect-cfg-with-pools
  [load-state : CompilerLoadSessionState]
  [path : (& str)]
  [source : (& str)]
  [seen : sym_i64_env.SymI64Env]
  [stdlib-roots : (& svec.Vec)]
  [expected-module : ast.AstMaybeModuleName]
  [cfgs : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]) : ResultCompilerLoadWithPaths
  (let
    [fallback : String (compiler-load-canonical-module-id-from-path path)]
    [parse-identity : CompilerLoadParseIdentity
      (compiler-load-parse-identity
        (& (string.copy path))
        (& fallback)
        expected-module)]
    [program
      (try
        (compiler-load-parse-source-diagnostic-escaping-with-pools
          (string.copy path)
          source
          cfgs
          pools))]
    (compiler-load-program-with-paths-and-roots-expect-cfg-with-pools
      load-state
      path
      program
      seen
      stdlib-roots
      expected-module
      cfgs
      pools
      parse-identity)))

(define (compiler-load-source
  [path : (& str)]
  [source : (& str)]
  [seen : sym_i64_env.SymI64Env]) : ResultCompilerLoad
  (compiler-load-drop-paths (compiler-load-source-with-paths path source seen)))

(define (compiler-load-file-with-paths-and-roots
  [path : (& str)]
  [seen : sym_i64_env.SymI64Env]
  [stdlib-roots : (& svec.Vec)]) : ResultCompilerLoadWithPaths
  (compiler-load-file-with-paths-and-roots-expect path seen stdlib-roots No))

(define (compiler-load-file-with-paths-and-roots-cfg
  [path : (& str)]
  [seen : sym_i64_env.SymI64Env]
  [stdlib-roots : (& svec.Vec)]
  [cfgs : sym_i64_env.SymI64Env]) : ResultCompilerLoadWithPaths
  (compiler-load-with-embedded-core-macro-prelude
    (compiler-load-file-with-paths-and-roots-expect-cfg
      path
      seen
      stdlib-roots
      No
      cfgs)
    stdlib-roots
    cfgs))

;; This API loads no prelude, but every embedded stdlib module calls the core
;; macros bare (`and` in `stdlib/format.tl`), and an explicit import of the
;; embedded `stdlib.core_macros` (its inline tests blanked) can be skipped as
;; an unused lazy import. So a load that resolved an embedded stdlib module and
;; holds no core macros gets the core-macro prelude ahead of its declarations,
;; as the CLI loads it (#11171).
(define (compiler-load-with-embedded-core-macro-prelude
  [loaded : ResultCompilerLoadWithPaths]
  [stdlib-roots : (& svec.Vec)]
  [cfgs : sym_i64_env.SymI64Env]) : ResultCompilerLoadWithPaths
  (match loaded
    [(Ok decls paths modules seen)
      (if (or
        (sym_i64_env.sym-i64-contains-id
          seen
          cbi.compiler-builtin-id-core-macros-module)
        (=
          (array-length
            (&
              (array-ref
                compiler-load-active-session-state.embedded-stdlib-provenance.resolved-embedded
                0)))
          0))
        (Ok decls paths modules seen)
        (match (compiler-load-core-macro-prelude-with-roots-cfg
          seen
          stdlib-roots
          cfgs)
          [(Ok macro-decls macro-paths macro-modules macro-seen)
            (Ok
              (compiler-load-decl-list-append (& macro-decls) (& decls))
              (compiler-load-decl-path-list-append (& macro-paths) (& paths))
              (compiler-load-decl-module-list-append
                (& macro-modules)
                (& modules))
              macro-seen)]
          [(Err diag) (Err diag)]))]
    [(Err diag) (Err diag)]))

(define (compiler-load-file-with-paths-and-roots-cfg-with-pools
  [load-state : CompilerLoadSessionState]
  [path : (& path str)]
  [seen : sym_i64_env.SymI64Env]
  [stdlib-roots : (& svec.Vec)]
  [cfgs : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]) : ResultCompilerLoadWithPaths
  (compiler-load-file-with-paths-and-roots-expect-cfg-with-pools
    load-state
    path
    seen
    stdlib-roots
    No
    cfgs
    pools))

(define (compiler-load-file-with-paths-and-roots-expect
  [path : (& str)]
  [seen : sym_i64_env.SymI64Env]
  [stdlib-roots : (& svec.Vec)]
  [expected-module : ast.AstMaybeModuleName]) : ResultCompilerLoadWithPaths
  (compiler-load-file-with-paths-and-roots-expect-cfg
    path
    seen
    stdlib-roots
    expected-module
    (parser.compiler-cfg-empty)))

(define (compiler-load-bind-path-dedup
  [loaded : ResultCompilerLoadWithPaths]
  [path-dedup : bool]
  [path-key-id : i64]) : ResultCompilerLoadWithPaths
  (match loaded
    [(Ok decls paths modules loaded-seen)
      (Ok
        decls
        paths
        modules
        (if path-dedup
          (sym_i64_env.sym-i64-bind-id loaded-seen path-key-id 1)
          loaded-seen))]
    [(Err diag) (Err diag)]))

(define (compiler-load-file-with-paths-and-roots-expect-cfg
  [path : (& str)]
  [seen : sym_i64_env.SymI64Env]
  [stdlib-roots : (& svec.Vec)]
  [expected-module : ast.AstMaybeModuleName]
  [cfgs : sym_i64_env.SymI64Env]) : ResultCompilerLoadWithPaths
  (compiler-load-file-with-paths-and-roots-expect-cfg-root
    (& (string.copy path))
    seen
    stdlib-roots
    expected-module
    (compiler-load-dirname path)
    cfgs))

(define (compiler-load-file-with-paths-and-roots-expect-cfg-with-pools
  [load-state : CompilerLoadSessionState]
  [path : (& path str)]
  [seen : sym_i64_env.SymI64Env]
  [stdlib-roots : (& svec.Vec)]
  [expected-module : ast.AstMaybeModuleName]
  [cfgs : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]) : ResultCompilerLoadWithPaths
  (compiler-load-file-with-paths-and-roots-expect-cfg-root-with-pools
    load-state
    (& (string.copy path))
    seen
    stdlib-roots
    expected-module
    (& (compiler-load-dirname path))
    cfgs
    pools))

(define (compiler-load-file-with-paths-and-roots-expect-cfg-root
  [path : (& str)]
  [seen : sym_i64_env.SymI64Env]
  [stdlib-roots : (& svec.Vec)]
  [expected-module : ast.AstMaybeModuleName]
  [import-root : String]
  [cfgs : sym_i64_env.SymI64Env]) : ResultCompilerLoadWithPaths
  (compiler-load-file-with-paths-and-roots-expect-cfg-root-cache-current
    (string.copy path)
    seen
    stdlib-roots
    expected-module
    import-root
    cfgs
    true))

(define (compiler-load-file-with-paths-and-roots-expect-cfg-root-with-pools
  [load-state : CompilerLoadSessionState]
  [path : (& str)]
  [seen : sym_i64_env.SymI64Env]
  [stdlib-roots : (& svec.Vec)]
  [expected-module : ast.AstMaybeModuleName]
  [import-root : (& str)]
  [cfgs : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]) : ResultCompilerLoadWithPaths
  (compiler-load-file-with-paths-and-roots-expect-cfg-root-cache-current-with-pools
    (& load-state)
    path
    seen
    stdlib-roots
    expected-module
    import-root
    cfgs
    true
    pools))

;; The classified import identity supplies the fallback and dedup policy.
;; Source imports adopt a declared module, while explicit expect APIs require
;; their caller's identity.
(define (compiler-load-file-with-paths-and-roots-expect-cfg-root-import-with-state-and-pools
  [load-state : CompilerLoadSessionState]
  [path : (& str)]
  [source-path-id : i64]
  [seen : sym_i64_env.SymI64Env]
  [stdlib-roots : (& svec.Vec)]
  [kind : ast.AstImportKind]
  [import-path : String]
  [expected-module : ast.AstMaybeModuleName]
  [import-root : (& str)]
  [cfgs : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [context-module : String]
  [context-module-id : i64]) : ResultCompilerLoadWithPaths
  (let
    [fallback : String
      (compiler-load-canonical-module-id-from-import-rooted
        kind
        (string.copy import-path)
        (& (string.copy path))
        (& (string.copy import-root)))]
    [source-module : String
      (compiler-load-canonical-source-module-from-import
        kind
        import-path
        (& (string.copy path))
        expected-module
        (& (string.copy context-module)))]
    (compiler-load-file-with-paths-and-roots-expect-cfg-root-cache-current-fallback-with-pools
      (& load-state)
      (string.copy path)
      source-path-id
      seen
      stdlib-roots
      expected-module
      true
      (& (string.copy import-root))
      cfgs
      true
      pools
      context-module-id
      fallback
      (string.copy source-module)
      (if (string.eq source-module context-module)
        context-module-id
        -1)
      (compiler-load-decl-owner-id-from-root import-root path))))

(define (compiler-load-file-with-paths-and-roots-expect-cfg-root-cache-current
  [path : String]
  [seen : sym_i64_env.SymI64Env]
  [stdlib-roots : (& svec.Vec)]
  [expected-module : ast.AstMaybeModuleName]
  [import-root : String]
  [cfgs : sym_i64_env.SymI64Env]
  [cache-current : bool]) : ResultCompilerLoadWithPaths
  (let
    [source-path-id : i64 (compiler-load-source-path-id path)]
    [path-key-id : i64
      (compiler-load-seen-path-key-id
        source-path-id
        cbi.compiler-builtin-id-fix-empty)]
    [path-dedup : bool (compiler-load-no-expected-module? expected-module)]
    (if (compiler-load-surface-summary-seen-expected-module?
      source-path-id
      expected-module
      seen)
      (compiler-load-seen-expected-module-with-paths
        (& compiler-load-active-session-state)
        path
        source-path-id
        expected-module
        false
        seen)
      (if (and path-dedup (sym_i64_env.sym-i64-contains-id seen path-key-id))
        (Ok
          (ast.ast-decl-list-new)
          (ast.ast-decl-path-list-new)
          (ast.ast-decl-module-list-new)
          seen)
        (let
          [fallback : String
            (compiler-load-canonical-module-id-from-path (string.copy path))]
          [parse-identity : CompilerLoadParseIdentity
            (CompilerLoadParseIdentity
              source-path-id
              (compiler-load-module-fallback-id-for-parse
                (& fallback)
                expected-module)
              cbi.compiler-builtin-id-fix-empty)]
          [parse-cfgs : sym_i64_env.SymI64Env cfgs]
          (if (compiler-load-module-source-on-disk?
            (& compiler-load-active-session-state)
            (& path))
            (let
              [unconfigured-suffix : CompilerLoadMaybePath
                (compiler-load-unconfigured-stdlib-disk-suffix
                  (& (compiler-load-serial-test-session-state))
                  (& path))]
              [verified-suffix : CompilerLoadMaybePath (CompilerLoadNoPath)]
              [program
                (match (& unconfigured-suffix)
                  [(CompilerLoadSomePath suffix)
                    (match (compiler-load-parse-verified-file-diagnostic-escaping
                      (string.copy path)
                      suffix
                      parse-cfgs)
                      [(OkVerified prog ok?)
                        (when
                          ok?
                          (set!
                            verified-suffix
                            (CompilerLoadSomePath (string.copy suffix))))
                        prog]
                      [(Err diag) (return (Err diag))])]
                  [(CompilerLoadNoPath)
                    (try
                      (if cache-current
                        (compiler-load-parse-file-diagnostic-session-id
                          (string.copy path)
                          source-path-id
                          stdlib-roots
                          parse-cfgs)
                        (compiler-load-parse-file-diagnostic-escaping
                          (string.copy path)
                          parse-cfgs)))])]
              [loaded : ResultCompilerLoadWithPaths
                (compiler-load-program-with-paths-and-roots-expect-cfg-root
                  (& path)
                  program
                  seen
                  stdlib-roots
                  expected-module
                  import-root
                  parse-cfgs
                  parse-identity)]
              (compiler-load-bind-path-dedup
                (compiler-load-stamp-verified-stdlib-disk-result-id
                  (& (compiler-load-serial-test-session-state))
                  loaded
                  source-path-id
                  (& path)
                  (& verified-suffix))
                path-dedup
                path-key-id))
            (match (compiler-load-embedded-stdlib-source-for-path
              (& (string.copy path)))
              [(CompilerEmbeddedStdlibSomeSource source)
                (let
                  [program
                    (try
                      (begin
                        (compiler-load-note-embedded-module!
                          (& (string.copy path)))
                        (if cache-current
                          (compiler-load-parse-embedded-source-diagnostic-session-id
                            (string.copy path)
                            source-path-id
                            (& (string.copy source))
                            parse-cfgs)
                          (compiler-load-parse-source-diagnostic-escaping
                            (string.copy path)
                            (& source)
                            parse-cfgs))))]
                  (compiler-load-bind-path-dedup
                    (compiler-load-stamp-result-provenance-id
                      (compiler-load-program-with-paths-and-roots-expect-cfg-root
                        (& (string.copy path))
                        program
                        seen
                        stdlib-roots
                        expected-module
                        (string.copy import-root)
                        parse-cfgs
                        parse-identity)
                      source-path-id
                      (& path)
                      (&
                        (compiler-load-embedded-stdlib-provenance-path (& path))))
                    path-dedup
                    path-key-id))]
              [(CompilerEmbeddedStdlibNoSource)
                (Err (compiler-load-source-read-diagnostic path))])))))))

(define (compiler-load-file-with-paths-and-roots-expect-cfg-root-cache-current-with-pools
  [load-state : (& CompilerLoadSessionState)]
  [path : (& str)]
  [seen : sym_i64_env.SymI64Env]
  [stdlib-roots : (& svec.Vec)]
  [expected-module : ast.AstMaybeModuleName]
  [import-root : (& str)]
  [cfgs : sym_i64_env.SymI64Env]
  [cache-current : bool]
  [pools : ast.AstNodePoolContext]) : ResultCompilerLoadWithPaths
  (let
    [fallback : String (compiler-load-canonical-module-id-from-path path)]
    (compiler-load-file-with-paths-and-roots-expect-cfg-root-cache-current-fallback-with-pools
      load-state
      (string.copy path)
      (compiler-load-source-path-id path)
      seen
      stdlib-roots
      expected-module
      false
      import-root
      cfgs
      cache-current
      pools
      cbi.compiler-builtin-id-fix-empty
      fallback
      ""
      cbi.compiler-builtin-id-fix-empty
      cbi.compiler-builtin-id-fix-empty)))

(define (compiler-load-file-with-paths-and-roots-expect-cfg-root-cache-current-fallback-with-pools
  [load-state : (& CompilerLoadSessionState)]
  [path : String]
  [source-path-id : i64]
  [seen : sym_i64_env.SymI64Env]
  [stdlib-roots : (& svec.Vec)]
  [expected-module : ast.AstMaybeModuleName]
  [adopt-declared-module : bool]
  [import-root : (& str)]
  [cfgs : sym_i64_env.SymI64Env]
  [cache-current : bool]
  [pools : ast.AstNodePoolContext]
  [context-module-id : i64]
  [module-id-fallback : String]
  [source-module-fallback : String]
  [source-module-fallback-id-hint : i64]
  [decl-owner-id : i64]) : ResultCompilerLoadWithPaths
  (let
    [path-dedup : bool (compiler-load-no-expected-module? expected-module)]
    [path-key-id : i64
      (compiler-load-seen-path-key-id source-path-id context-module-id)]
    (if (compiler-load-session-state-surface-summary-seen-expected-module?
      load-state
      source-path-id
      expected-module
      seen)
      (compiler-load-seen-expected-module-with-paths
        load-state
        path
        source-path-id
        expected-module
        adopt-declared-module
        seen)
      (if (and path-dedup (sym_i64_env.sym-i64-contains-id seen path-key-id))
        (Ok
          (ast.ast-decl-list-new)
          (ast.ast-decl-path-list-new)
          (ast.ast-decl-module-list-new)
          seen)
        (let
          [parse-identity : CompilerLoadParseIdentity
            (CompilerLoadParseIdentity
              source-path-id
              (compiler-load-module-fallback-id-for-parse
                (& (string.copy module-id-fallback))
                expected-module)
              decl-owner-id)]
          [module-id-fallback-id : i64 parse-identity.module-fallback-id]
          [source-module-fallback-id : i64
            (cond
              [(>= source-module-fallback-id-hint 0)
                source-module-fallback-id-hint]
              [(= (string.string-length source-module-fallback) 0)
                cbi.compiler-builtin-id-fix-empty]
              [(string.eq source-module-fallback module-id-fallback)
                module-id-fallback-id]
              [else
                (compiler-load-parse-context-name-id source-module-fallback)])]
          [parse-cfgs : sym_i64_env.SymI64Env cfgs]
          [serve : bool
            (compiler-load-session-state-parsed-programs-serve?
              load-state
              cache-current)]
          [consumer : CompilerLoadParsedProgramConsumer
            (CompilerLoadParsedProgramConsumer
              true
              (string.copy path)
              seen
              (string.copy module-id-fallback)
              parse-identity.module-fallback-id)]
          (if (compiler-load-module-source-on-disk? load-state (& path))
            (let
              [unconfigured-suffix : CompilerLoadMaybePath
                (compiler-load-unconfigured-stdlib-disk-suffix
                  load-state
                  (& path))]
              [verified-suffix : CompilerLoadMaybePath (CompilerLoadNoPath)]
              [program
                (match (& unconfigured-suffix)
                  [(CompilerLoadSomePath suffix)
                    (match (compiler-load-parse-verified-file-diagnostic-detached-with-pools
                      load-state
                      (string.copy path)
                      suffix
                      parse-cfgs
                      pools)
                      [(OkVerified prog ok?)
                        (when
                          ok?
                          (set!
                            verified-suffix
                            (CompilerLoadSomePath (string.copy suffix))))
                        prog]
                      [(Err diag)
                        (try
                          (compiler-load-session-state-recover-file-program
                            load-state
                            (& path)
                            diag
                            parse-cfgs
                            pools))])]
                  [(CompilerLoadNoPath)
                    (try
                      (match (compiler-load-session-state-parse-shared
                        load-state
                        serve
                        cache-current
                        CompilerLoadProgramFile
                        (& path)
                        source-path-id
                        (& "")
                        parse-cfgs
                        pools
                        (& consumer)
                        stdlib-roots)
                        [(Ok program)
                          (parser.ResultAstProgramDiagnostic.Ok program)]
                        [(Err failure)
                          (compiler-load-session-state-recover-file-program
                            load-state
                            (& path)
                            failure
                            parse-cfgs
                            pools)]))])]
              (compiler-load-bind-path-dedup
                (compiler-load-stamp-verified-stdlib-disk-result-id
                  load-state
                  (compiler-load-program-with-paths-and-roots-expect-cfg-root-fallback-with-pools
                    load-state
                    (& (string.copy path))
                    program
                    seen
                    stdlib-roots
                    expected-module
                    adopt-declared-module
                    (string.copy import-root)
                    parse-cfgs
                    pools
                    (string.copy module-id-fallback)
                    parse-identity
                    (string.copy source-module-fallback)
                    source-module-fallback-id)
                  source-path-id
                  (& path)
                  (& verified-suffix))
                path-dedup
                path-key-id))
            (match (compiler-load-embedded-stdlib-source-for-path
              (& (string.copy path)))
              [(CompilerEmbeddedStdlibSomeSource source)
                (let
                  [program
                    (try
                      (begin
                        (compiler-load-session-state-note-stdlib-origin!
                          load-state
                          (& (string.copy path))
                          true)
                        (match (compiler-load-session-state-parse-shared
                          load-state
                          serve
                          cache-current
                          CompilerLoadProgramEmbedded
                          (& path)
                          source-path-id
                          (& source)
                          parse-cfgs
                          pools
                          (& consumer)
                          stdlib-roots)
                          [(Ok program)
                            (parser.ResultAstProgramDiagnostic.Ok program)]
                          [(Err failure)
                            (compiler-load-session-state-recover-source-program
                              load-state
                              (& path)
                              (& source)
                              failure
                              parse-cfgs
                              pools)])))]
                  (compiler-load-bind-path-dedup
                    (compiler-load-stamp-result-provenance-id
                      (compiler-load-program-with-paths-and-roots-expect-cfg-root-fallback-with-pools
                        load-state
                        (& (string.copy path))
                        program
                        seen
                        stdlib-roots
                        expected-module
                        adopt-declared-module
                        (string.copy import-root)
                        parse-cfgs
                        pools
                        (string.copy module-id-fallback)
                        parse-identity
                        (string.copy source-module-fallback)
                        source-module-fallback-id)
                      source-path-id
                      (& path)
                      (&
                        (compiler-load-embedded-stdlib-provenance-path (& path))))
                    path-dedup
                    path-key-id))]
              [(CompilerEmbeddedStdlibNoSource)
                (Err (compiler-load-source-read-diagnostic path))])))))))

(define (compiler-load-source-fallback-with-pools
  [state : (& CompilerLoadSessionState)]
  [path : (& str)]
  [seen : sym_i64_env.SymI64Env]
  [stdlib-roots : (& svec.Vec)]
  [expected-module : ast.AstMaybeModuleName]
  [cfgs : sym_i64_env.SymI64Env]
  [module-id-fallback : String]
  [source-module-fallback : (& str)]
  [pools : ast.AstNodePoolContext]) : ResultCompilerLoadWithPaths
  (compiler-load-file-with-paths-and-roots-expect-cfg-root-cache-current-fallback-with-pools
    (& (compiler-load-session-state-shared-view state))
    (string.copy path)
    (compiler-load-source-path-id path)
    seen
    stdlib-roots
    expected-module
    false
    (& (compiler-load-dirname path))
    cfgs
    true
    pools
    cbi.compiler-builtin-id-fix-empty
    module-id-fallback
    (string.copy source-module-fallback)
    (if (= (string.string-length source-module-fallback) 0)
      cbi.compiler-builtin-id-fix-empty
      -1)
    cbi.compiler-builtin-id-fix-empty))

(define (compiler-load-file-with-paths-and-roots-expect-cfg-fallback
  [path : (& str)]
  [seen : sym_i64_env.SymI64Env]
  [stdlib-roots : (& svec.Vec)]
  [expected-module : ast.AstMaybeModuleName]
  [cfgs : sym_i64_env.SymI64Env]
  [module-id-fallback : String]
  [source-module-fallback : (& str)]) : ResultCompilerLoadWithPaths
  (compiler-load-set-local-stdlib-tree! (& (compiler-load-dirname path)))
  (let
    [pools : ast.AstNodePoolContext (ast.ast-node-pool-context-capture-active)]
    [result : ResultCompilerLoadWithPaths
      (compiler-load-source-fallback-with-pools
        (& (compiler-load-serial-test-session-state))
        path
        seen
        stdlib-roots
        expected-module
        cfgs
        module-id-fallback
        source-module-fallback
        pools)]
    (unsafe
      (ast.ast-node-pool-context-install! pools))
    result))

;; A metadata-only closure can refer to stdlib modules omitted from the TLI
;; catalog. Load their declarations before the projected imports that use them.
;; Package dependencies pass their source path for package-relative lookup.
(define (compiler-load-tli-complete-source-stdlib!
  [state : (& CompilerLoadSessionState)]
  [importer-path : (& str)]
  [stdlib-roots : (& svec.Vec)]
  [cfgs : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]
  [decls : ast.AstDeclList]
  [paths : ast.AstDeclPathList]
  [modules : ast.AstDeclModuleList]
  [seen : sym_i64_env.SymI64Env]) : ResultCompilerLoadWithPaths
  (let
    [pending : (__tl_dyn-array String)
      (compiler-load-session-state-tli-take-pending-source-stdlib! state)]
    [out-decls : ast.AstDeclList (ast.ast-decl-list-new)]
    [out-paths : ast.AstDeclPathList (ast.ast-decl-path-list-new)]
    [out-modules : ast.AstDeclModuleList (ast.ast-decl-module-list-new)]
    [out-seen : sym_i64_env.SymI64Env seen]
    (for [idx (iterator.range 0 (array-length pending))]
      (let
        [module-name : (& pending str) (& (array-ref pending idx))]
        [module-id : i64 (ci.intern (string.copy module-name))]
        (compiler-load-session-state-tli-note-source-stdlib-needed!
          state
          module-name)
        (unless
          (sym_i64_env.sym-i64-contains-id out-seen module-id)
          (let
            [module-path : String
              (compiler-load-dotted-module-path-uncached module-name)]
            (match (if (= (string.string-length importer-path) 0)
              (compiler-load-resolve-stdlib-module-path
                importer-path
                module-path
                stdlib-roots
                (compiler-load-local-stdlib-tree-or-cwd))
              (compiler-load-resolve-import-result-with-roots
                importer-path
                module-path
                stdlib-roots))
              [(ManifestError diag) (return (Err diag))]
              [(Err msg)
                (return
                  (Err
                    (box
                      (cdiag.compiler-diagnostic-at-start
                        (string.copy importer-path)
                        (str_cat.str-cat
                          (string.copy
                            (& compiler-load-tli-hydration-error-prefix))
                          msg)))))]
              [(Ok resolved)
                (let
                  [previous : ast.AstPoolSelection
                    (ast.ast-pool-selection-save)]
                  [loaded : ResultCompilerLoadWithPaths
                    (compiler-load-source-fallback-with-pools
                      state
                      (& resolved)
                      out-seen
                      stdlib-roots
                      (Some module-id)
                      cfgs
                      (string.copy module-name)
                      module-name
                      pools)]
                  (unsafe
                    (ast.ast-pool-selection-restore! previous))
                  (match loaded
                    [(Err diag)
                      (return
                        (Err
                          (compiler-load-tli-hydration-diagnostic
                            (& (deref diag)))))]
                    [(Ok src-decls src-paths src-modules src-seen)
                      (set!
                        out-decls
                        (compiler-load-decl-list-append
                          (& out-decls)
                          (& src-decls)))
                      (set!
                        out-paths
                        (compiler-load-decl-path-list-append
                          (& out-paths)
                          (& src-paths)))
                      (set!
                        out-modules
                        (compiler-load-decl-module-list-append
                          (& out-modules)
                          (& src-modules)))
                      (set! out-seen src-seen)]))])))))
    (if (= (ast.ast-decl-list-len (& out-decls)) 0)
      (Ok decls paths modules out-seen)
      (Ok
        (compiler-load-decl-list-append (& out-decls) (& decls))
        (compiler-load-decl-path-list-append (& out-paths) (& paths))
        (compiler-load-decl-module-list-append (& out-modules) (& modules))
        out-seen))))

(define (compiler-load-entry-file-with-paths-and-roots-cfg
  [path : (& str)]
  [seen : sym_i64_env.SymI64Env]
  [stdlib-roots : (& svec.Vec)]
  [cfgs : sym_i64_env.SymI64Env]) : ResultCompilerLoadWithPaths
  (compiler-load-set-local-stdlib-tree! (& (compiler-load-dirname path)))
  (compiler-load-file-with-paths-and-roots-expect-cfg-root-cache-current
    (string.copy path)
    seen
    stdlib-roots
    No
    (compiler-load-dirname path)
    cfgs
    false))

(define (compiler-load-entry-file-with-paths-and-roots-cfg-with-pools
  [load-state : (& CompilerLoadSessionState)]
  [path : (& path str)]
  [seen : sym_i64_env.SymI64Env]
  [stdlib-roots : (& svec.Vec)]
  [cfgs : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]) : ResultCompilerLoadWithPaths
  (compiler-load-set-local-stdlib-tree! (& (compiler-load-dirname path)))
  (compiler-load-file-with-paths-and-roots-expect-cfg-root-cache-current-with-pools
    load-state
    (& (string.copy path))
    seen
    stdlib-roots
    No
    (& (compiler-load-dirname path))
    cfgs
    false
    pools))

(define (compiler-load-package-hex-digit [n : i64]) : String
  (cond
    [(= n 0) "0"]
    [(= n 1) "1"]
    [(= n 2) "2"]
    [(= n 3) "3"]
    [(= n 4) "4"]
    [(= n 5) "5"]
    [(= n 6) "6"]
    [(= n 7) "7"]
    [(= n 8) "8"]
    [(= n 9) "9"]
    [(= n 10) "a"]
    [(= n 11) "b"]
    [(= n 12) "c"]
    [(= n 13) "d"]
    [(= n 14) "e"]
    [else "f"]))

(define (compiler-load-package-hex-byte [n : i64]) : String
  (str_cat.str-cat
    (compiler-load-package-hex-digit (/ n 16))
    (compiler-load-package-hex-digit (% n 16))))

(define (compiler-load-package-symbol-char
  [text : (& text str)]
  [idx : i64]
  [c : char]) : String
  (cond
    [(or
        (and (>= c 'A') (<= c 'Z'))
        (and (>= c 'a') (<= c 'z'))
        (and (>= c '0') (<= c '9'))
        (= c '_'))
      (string.substring text idx 1)]
    [(= c '-') "_"]
    [(= c '?') "_question"]
    [(= c '!') "_bang"]
    [(= c '+') "_plus"]
    [(= c '*') "_star"]
    [(= c '/') "_slash"]
    [(= c '=') "_eq"]
    [(= c '<') "_lt"]
    [(= c '>') "_gt"]
    [(= c ':') "_colon"]
    [else
      (str_cat.str-cat
        "_u"
        (compiler-load-package-hex-byte (compiler-load-char-code-at text idx)))]))

(define (compiler-load-package-asm-safe-symbol [name : (& str)]) : String
  (let
    [i : i64 0]
    [n : i64 (string.string-length name)]
    [out : String ""]
    [emitted : bool false]
    [pending-separator : bool false]
    (while (< i n)
      (if (compiler-load-package-tl-extension-at? name i)
        (+= i 3)
        (let
          [c : char (string.string-ref name i)]
          (if (compiler-load-package-symbol-separator? c)
            (begin
              (if emitted
                (set! pending-separator true)
                unit)
              (+= i 1))
            (begin
              (when
                pending-separator
                (set! out (str_cat.str-cat out "_" ""))
                (set! pending-separator false))
              (set!
                out
                (str_cat.str-cat
                  out
                  (compiler-load-package-symbol-char name i c)
                  ""))
              (set! emitted true)
              (+= i 1))))))
    out))

(define (compiler-load-package-symbol-separator? [c : char]) : bool
  (or (= c '/') (= c '\\') (= c ':') (= c '.')))

(define (compiler-load-package-tl-extension-at?
  [name : (& name str)]
  [idx : i64]) : bool
  (let
    [n : i64 (string.string-length name)]
    [after : i64 (+ idx 3)]
    (and
      (<= after n)
      (= (string.string-ref name idx) '.')
      (= (string.string-ref name (+ idx 1)) 't')
      (= (string.string-ref name (+ idx 2)) 'l')
      (or
        (= after n)
        (compiler-load-package-symbol-separator? (string.string-ref name after))))))

(define (compiler-load-package-module-key [module : String] [name : String]) : String
  (if (= (string.string-length module) 0)
    name
    (str_cat.str-cat module "/" name)))

(define (compiler-load-package-module-id-normalized
  [entry-path : (& str)]
  [decl-path : String]) : String
  (let
    [decl-path : String (compiler-load-canonical-stdlib-path decl-path)]
    [base : String (compiler-load-dirname entry-path)]
    [base-len : i64 (string.string-length base)]
    [decl-len : i64 (string.string-length decl-path)]
    (if (and (> base-len 0) (compiler-load-string-prefix-at? decl-path base 0))
      (string.substring decl-path base-len (- decl-len base-len))
      decl-path)))

(define (compiler-load-package-module-logical-name-normalized
  [entry-path : String]
  [decl-path : String]
  [source-name : String]) : String
  (if (and (string.eq decl-path entry-path) (string.eq source-name "main"))
    "main"
    (str_cat.str-cat
      (compiler-load-package-module-id-normalized (& entry-path) decl-path)
      "::"
      source-name)))

(define (compiler-load-package-entry-main-normalized?
  [entry-path : String]
  [decl-path : String]
  [source-name : String]) : bool
  (and (string.eq decl-path entry-path) (string.eq source-name "main")))

(define (compiler-load-root-prefix [root : (& root str)]) : String
  (compiler-load-join-root-path (string.copy root) ""))

(define (compiler-load-path-under-root?
  [path : (& path str)]
  [root : (& root str)]) : bool
  (let
    [prefix : String (compiler-load-root-prefix root)]
    [prefix-len : i64 (string.string-length prefix)]
    (and (> prefix-len 0) (compiler-load-string-prefix-at? path prefix 0))))

(define (compiler-load-owned-path-from-root
  [owner : String]
  [root : (& str)]
  [path : String]) : String
  (let
    [prefix : String (compiler-load-root-prefix root)]
    [prefix-len : i64 (string.string-length prefix)]
    [path-len : i64 (string.string-length path)]
    (cond
      [(= prefix-len 0)
        (if (compiler-load-absolute-path? path)
          path
          (str_cat.str-cat owner "/" (compiler-load-normalize-path path)))]
      [(compiler-load-path-under-root? path root)
        (str_cat.str-cat
          owner
          "/"
          (compiler-load-normalize-path
            (string.substring path prefix-len (- path-len prefix-len))))]
      [(and
          (or
            (compiler-load-string-prefix-at? root "./" 0)
            (compiler-load-string-prefix-at? root ".\\" 0))
          (not (string.contains root "..")))
        path]
      [else
        (let
          [norm-path : String (compiler-load-normalize-path (& path))]
          [norm-root : String (compiler-load-normalize-path root)]
          [norm-prefix : String (compiler-load-root-prefix (& norm-root))]
          [norm-prefix-len : i64 (string.string-length norm-prefix)]
          [norm-path-len : i64 (string.string-length norm-path)]
          (if (and
            (> norm-prefix-len 0)
            (compiler-load-path-under-root? (& norm-path) (& norm-root)))
            (str_cat.str-cat
              owner
              "/"
              (compiler-load-normalize-path
                (string.substring
                  norm-path
                  norm-prefix-len
                  (- norm-path-len norm-prefix-len))))
            path))])))

(define (compiler-load-stdlib-owner-root? [root : (& str)]) : bool
  (let
    [normalized : String (compiler-load-normalize-path root)]
    [base : String (fs.basename (& normalized))]
    (string.eq base "stdlib")))

;: The `stdlib/` path of PATH when it lies under a configured root named
;: `stdlib`, else PATH. Path and roots compare as cwd-joined normalized paths,
;: so every spelling of one file under one root names the same module. A path
;: already spelled `stdlib/...` is a logical stdlib path (an embedded source or
;: a canonical stdlib spelling) and is never joined onto CWD.
(define (compiler-load-stdlib-owned-path-at
  [cwd : (& str)]
  [path : String]
  [roots : (& svec.Vec)]) : String
  (when
    (compiler-load-stdlib-import? (& path))
    (return (compiler-load-normalize-path (& path))))
  (let
    [absolute : String (compiler-load-canonical-path-at cwd (& path))]
    [path-len : i64 (string.string-length (& absolute))]
    [i : i64 0]
    [n : i64 (svec.len roots)]
    [found : bool false]
    [out : String ""]
    (while (and (not found) (< i n))
      (let
        [root : String
          (compiler-load-canonical-path-at cwd (& (svec.get roots i "")))]
        [prefix : String (compiler-load-root-prefix (& root))]
        [prefix-len : i64 (string.string-length prefix)]
        (if (and
          (compiler-load-stdlib-owner-root? (& root))
          (> prefix-len 0)
          (compiler-load-string-prefix-at? (& absolute) (& prefix) 0))
          (begin
            (set! found true)
            (set!
              out
              (str_cat.str-cat
                "stdlib/"
                (string.substring
                  (& absolute)
                  prefix-len
                  (- path-len prefix-len)))))
          (+= i 1))))
    (if found
      out
      path)))

(define (compiler-load-stdlib-owned-path-from-roots
  [path : String]
  [stdlib-roots : (& svec.Vec)]) : String
  (compiler-load-stdlib-owned-path-at
    (& compiler-load-active-session-state.invocation-paths.cwd)
    path
    (&
      (compiler-load-roots-with-env
        (owned_view.compiler-owned-reference-shared-view stdlib-roots)))))

;: The dotted module of a stdlib source PATH under a configured stdlib root,
;: whatever its spelling, or "" for any other path.
(define (compiler-load-stdlib-source-module-id-from-roots
  [path : (& str)]
  [stdlib-roots : (& svec.Vec)]) : String
  (let
    [owned : String
      (compiler-load-stdlib-owned-path-from-roots
        (compiler-load-normalize-path path)
        stdlib-roots)]
    (if (compiler-load-stdlib-source-module-import? (& owned))
      (compiler-load-canonical-module-id-from-path (& owned))
      "")))

(define (compiler-load-module-fallback-from-roots
  [path : (& str)]
  [stdlib-roots : (& svec.Vec)]
  [fallback : String]
  [fallback-id : i64]) : CompilerLoadModuleFallback
  (let
    [stdlib-module : String
      (compiler-load-stdlib-source-module-id-from-roots path stdlib-roots)]
    (cond
      [(= (string.string-length (& stdlib-module)) 0)
        (CompilerLoadModuleFallback fallback fallback-id false)]
      [(string.eq (& stdlib-module) (& fallback))
        (CompilerLoadModuleFallback fallback fallback-id true)]
      [else
        (let
          [module-id : i64
            (compiler-load-parse-context-name-id (& stdlib-module))]
          (CompilerLoadModuleFallback stdlib-module module-id true))])))

;; A source module's dotted identity corresponds to a path relative to
;; its import root. Generated modules can share that path as provenance.
(define (compiler-load-path-suffix? [path : (& str)] [suffix : (& str)]) : bool
  (let
    [start : i64 (- (string.string-length path) (string.string-length suffix))]
    (and
      (>= start 0)
      (or
        (= start 0)
        (compiler-load-path-separator? (string.string-ref path (- start 1))))
      (string.is-string-prefix-at path suffix start))))

(define (compiler-load-module-path-suffix?
  [path : (& str)]
  [module-id : i64]
  [module : (& str)]) : bool
  (compiler-load-path-suffix?
    path
    (& (compiler-load-dotted-module-path-id module-id module))))

(define (compiler-load-replay-module-id-from-path [path : (& str)]) : String
  (let
    [roots : svec.Vec (compiler-load-session-stdlib-roots-snapshot)]
    [stdlib-path : String
      (compiler-load-stdlib-owned-path-from-roots
        (compiler-load-canonical-stdlib-path (string.copy path))
        (& roots))]
    (when
      (compiler-load-stdlib-import? (& stdlib-path))
      (return (compiler-load-canonical-module-id-from-path (& stdlib-path))))
    (let
      [absolute : String (compiler-load-canonical-path path)]
      [relative : String
        (compiler-load-root-relative-path
          (& compiler-load-active-session-state.invocation-paths.cwd)
          (& absolute))]
      [best : String relative]
      (for [index (iterator.range 0 (svec.len (& roots)))]
        (let
          [relative : String
            (compiler-load-root-relative-path
              (& (svec.get (& roots) index ""))
              (& absolute))]
          (when
            (and
              (not (compiler-load-absolute-path? (& relative)))
              (<
                (string.string-length (& relative))
                (string.string-length (& best))))
            (set! best relative))))
      (compiler-load-canonical-module-id-from-path
        (&
          (if (compiler-load-absolute-path? (& best))
            (fs.basename path)
            best))))))

(define (compiler-load-package-owned-path
  [package-owner : String]
  [package-root : (& str)]
  [stdlib-roots : (& svec.Vec)]
  [path : String]) : String
  (let
    [stdlib-path : String
      (if (compiler-load-stdlib-import? path)
        (compiler-load-normalize-path path)
        (compiler-load-stdlib-owned-path-from-roots
          (string.copy path)
          stdlib-roots))]
    (if (compiler-load-stdlib-import? stdlib-path)
      stdlib-path
      (if (= (string.string-length package-owner) 0)
        path
        (compiler-load-owned-path-from-root package-owner package-root path)))))

(define (compiler-load-package-owned-path-cached!
  [cache : (&mut cache load_i64_i64_map.Map)]
  [package-owner : String]
  [package-root : (& str)]
  [stdlib-roots : (& svec.Vec)]
  [path : String]
  [path-id : i64]
  [force-source? : bool]) : i64
  (match (load_i64_i64_map.get cache path-id)
    [(LookupFound owned-id) owned-id]
    [(LookupMissing)
      (let
        [source-producer-path : CompilerLoadMaybePath
          (if force-source?
            (compiler-load-package-source-producer-path (& path))
            (CompilerLoadNoPath))]
        [owned : String
          (match source-producer-path
            [(CompilerLoadSomePath owned) owned]
            [(CompilerLoadNoPath)
              (compiler-load-package-owned-path
                package-owner
                package-root
                stdlib-roots
                path)])]
        [owned-id : i64 (ci.intern-generated-canonical-name owned)]
        (load_i64_i64_map.insert-ref! cache path-id owned-id)
        owned-id)]))

(define (compiler-load-param-type-list [params : (& ast.AstParamList)]) : ast.AstTypeList
  (let
    [out : ast.AstTypeList
      (ast.ast-type-list-with-capacity (ast.ast-param-list-len params))]
    (compiler-load-param-type-list-into params 0 (&mut out))
    out))

(define (compiler-load-param-type-list-into
  [params : (& params ast.AstParamList)]
  [index : i64]
  [out : (&mut out ast.AstTypeList)]) : unit
  (unless
    (>= index (ast.ast-param-list-len params))
    (match (ast.ast-param-list-get params index (ast.ast-param-fallback))
      [(Param _ ty _)
        (ast.ast-type-list-push out (ast.ast-node-pool-reader-type-push (& ty)))])
    (compiler-load-param-type-list-into params (+ index 1) out)))

(define (compiler-load-package-tlci-path
  [profile : pkg_profile.PackageProfile]
  [manifest-dir : String]
  [package-name : String]) : String
  (compiler-load-join-root-path
    (compiler-load-join-root-path
      (compiler-load-join-root-path manifest-dir "target")
      (pkg_profile.package-profile-name profile))
    (str_cat.str-cat package-name ".tlci")))

(define (compiler-load-package-tli-path
  [profile : pkg_profile.PackageProfile]
  [manifest-dir : String]
  [package-name : String]) : String
  (compiler-load-join-root-path
    (compiler-load-join-root-path
      (compiler-load-join-root-path manifest-dir "target")
      (pkg_profile.package-profile-name profile))
    (str_cat.str-cat package-name ".tli")))

(define (compiler-load-path-list-head-or
  [paths : (& ast.AstDeclPathList)]
  [fallback : String]) : String
  (match (ast.ast-decl-path-list-step paths)
    [(Cons path _) path]
    [(Nil) fallback]))

(define (compiler-load-path-list-tail [paths : (& ast.AstDeclPathList)]) : ast.AstDeclPathList
  (match (ast.ast-decl-path-list-step paths)
    [(Cons _ rest)
      (let
        [rest : ast.AstDeclPathList rest]
        rest)]
    [(Nil) (ast.ast-decl-path-list-new)]))

(define (compiler-load-package-owned-decl-entry-main-normalized?
  [normalized-entry-path : String]
  [_module : (& str)]
  [decl-path : (& str)]
  [decl : (& ast.AstDecl)]) : bool
  (match decl
    [(DefFn decl-meta name _ _ _ _)
      (compiler-load-package-entry-main-normalized?
        normalized-entry-path
        (compiler-load-normalize-path decl-path)
        (ci.intern-str name))]
    [(Unsafe inner-box)
      (compiler-load-package-owned-decl-entry-main-normalized?
        normalized-entry-path
        _module
        decl-path
        (& (deref inner-box)))]
    [_ false]))

(define (compiler-load-package-owned-paths-for-decls-in-module
  [package-owner : (& str)]
  [package-root : (& str)]
  [stdlib-roots : (& svec.Vec)]
  [entry-path : (& str)]
  [decls : ast.AstDeclList]
  [paths : ast.AstDeclPathList]
  [module : String]) : ast.AstDeclPathList
  (let
    [count : i64 (ast.ast-decl-list-len (& decls))]
    [decl-cursor : ast.AstDeclList decls]
    [path-cursor : ast.AstDeclPathList paths]
    [current-module : String module]
    [out : ast.AstDeclPathList (ast.ast-decl-path-list-with-capacity count)]
    [normalized-entry-path : String (compiler-load-normalize-path entry-path)]
    [owned-cache : load_i64_i64_map.Map
      (load_i64_i64_map.with-capacity (+ (* count 2) 16))]
    [force-source? : bool (compiler-load-dependency-tlci-force-source?)]
    [done : bool false]
    (while (not done)
      (match (ast.ast-decl-list-step decl-cursor)
        [(Nil) (set! done true)]
        [(Cons decl rest)
          (let
            [decl-path : String
              (compiler-load-path-list-head-or
                (& path-cursor)
                (string.copy entry-path))]
            [decl-path-id : i64
              (ast.ast-decl-path-list-owner-id
                (& path-cursor)
                0
                cbi.compiler-builtin-id-fix-empty)]
            [decl-provenance-id : i64
              (ast.ast-decl-path-list-provenance-id
                (& path-cursor)
                0
                cbi.compiler-builtin-id-fix-empty)]
            [owned-path-id : i64
              (if (compiler-load-package-owned-decl-entry-main-normalized?
                (string.copy normalized-entry-path)
                (& (string.copy current-module))
                (& (string.copy decl-path))
                (& decl))
                cbi.compiler-builtin-id-fix-empty
                (compiler-load-package-owned-path-cached!
                  (&mut owned-cache)
                  (string.copy package-owner)
                  (& (string.copy package-root))
                  stdlib-roots
                  decl-path
                  decl-path-id
                  force-source?))]
            [owned-path : String (ci.intern-str owned-path-id)]
            (ast.ast-decl-path-list-push-with-owner-and-provenance-id
              (&mut out)
              owned-path
              owned-path-id
              decl-provenance-id)
            (match decl
              [(Module name) (set! current-module (ci.intern-str name))]
              [_ unit])
            (set! decl-cursor rest)
            (set! path-cursor (compiler-load-path-list-tail (& path-cursor))))]))
    out))

(define (compiler-load-package-owned-paths-for-decls
  [package-owner : (& str)]
  [package-root : (& str)]
  [stdlib-roots : (& svec.Vec)]
  [entry-path : (& str)]
  [decls : (& ast.AstDeclList)]
  [paths : (& ast.AstDeclPathList)]) : ast.AstDeclPathList
  (compiler-load-package-owned-paths-for-decls-in-module
    package-owner
    package-root
    stdlib-roots
    entry-path
    (owned_view.compiler-owned-reference-shared-view decls)
    (owned_view.compiler-owned-reference-shared-view paths)
    ""))

(define (compiler-load-package-entry-manifest-missing [source-path : String])
  (:cold) : (Box cdiag.CompilerDiagnostic)
  (box
    (cdiag.compiler-diagnostic-package-at-start
      ManifestRead
      (string.copy (& source-path))
      (str_cat.str-cat
        "compiler-load: dependency package manifest not found for "
        source-path))))

(define (compiler-load-package-entry-for-source [source-path : String]) : ResultCompilerLoadPackageEntry
  (match (compiler-load-discover-manifest (& (string.copy source-path)))
    [(CompilerLoadNoPath)
      (Err (compiler-load-package-entry-manifest-missing source-path))]
    [(CompilerLoadSomePath manifest-path)
      (match (compiler-load-read-manifest (& manifest-path))
        [(Err diag) (Err diag)]
        [(Ok manifest)
          (let
            [manifest-dir : String (compiler-load-dirname manifest-path)]
            (Ok
              (CompilerLoadPackageEntry
                (compiler-load-normalize-path
                  (compiler-load-join-root-path
                    (string.copy manifest-dir)
                    manifest.entry))
                manifest-dir
                manifest.name
                manifest.version
                manifest.settings)))])]))

;; A source dependency may be nested inside the consumer's root. Use its own
;; manifest even when its disk path also falls under the consumer's directory.
(define (compiler-load-package-source-producer-path [path : (& str)]) : CompilerLoadMaybePath
  (if (and
    (not (compiler-load-stdlib-provider-path? path))
    (match (fs.try-file-kind path)
      [(OkFsFileKind kind) (fs.file-kind-regular? kind)]
      [_ false]))
    (let
      [source : String (compiler-load-canonical-path path)]
      (match (compiler-load-package-entry-for-source (string.copy (& source)))
        [(Ok entry)
          (CompilerLoadSomePath
            (compiler-load-owned-path-from-root
              entry.owner
              (& entry.manifest-dir)
              source))]
        [(Err _) (CompilerLoadNoPath)]))
    (CompilerLoadNoPath)))

(define (compiler-load-path-in-package-dependency?
  [path : (& str)]
  [manifest-dir : (& str)]
  [deps : (& CompilerPkgDeps)]) : bool
  (if (compiler-load-synthetic-provenance-path? path)
    false
    (begin
      (for [index
        (iterator.range 0 (compiler-pkg-dep-list-count (& deps.ordered)))]
        (let
          [dep : CompilerPkgDep
            (compiler-pkg-dep-list-at (& deps.ordered) index)]
          (when
            (compiler-load-path-under-root?
              path
              (&
                (compiler-load-normalize-path
                  (compiler-load-join-root-path
                    (string.copy manifest-dir)
                    (string.copy dep.path)))))
            (return true))))
      false)))

(define (compiler-load-same-source-path-id? [a : i64] [b : i64]) : bool
  (or
    (= a b)
    (and
      (> a 1)
      (> b 1)
      (ci.intern-renderable-id? a)
      (ci.intern-renderable-id? b)
      (let
        [pa : String (ci.intern-str a)]
        [pb : String (ci.intern-str b)]
        (and
          (not (compiler-load-synthetic-provenance-path? (& pa)))
          (not (compiler-load-synthetic-provenance-path? (& pb)))
          (string.eq
            (compiler-load-canonical-path (& pa))
            (compiler-load-canonical-path (& pb))))))))

;; A module identity has one recorded holder. A package import that finds its
;; module already held by another source would lose its declarations and bind
;; its alias to that source. Local sources may share a module among themselves.
(define (compiler-load-package-import-identity-taken?
  [source-path-id : i64]
  [module : ast.AstMaybeModuleName]
  [seen : sym_i64_env.SymI64Env]
  [package-externs : bool]
  [manifest-dir : (& str)]
  [deps : (& CompilerPkgDeps)]) : bool
  (match module
    [(Some module-id)
      (let
        [holder : i64 (sym_i64_env.sym-i64-lookup-id-or (& seen) module-id -1)]
        (and
          (not (= module-id cbi.compiler-builtin-id-fix-empty))
          (>= holder 0)
          (not (compiler-load-same-source-path-id? holder source-path-id))
          (or
            package-externs
            (and
              (> holder 1)
              (compiler-load-path-in-package-dependency?
                (& (ci.intern-str holder))
                manifest-dir
                deps)))))]
    [(No) false]))

;; Check every module hydrated in the transitive closure of a package
;; dependency import against the pre-import holder table.
(define (compiler-load-imported-closure-identity-taken?
  [imported-decls : (& ast.AstDeclList)]
  [imported-paths : (& ast.AstDeclPathList)]
  [seen : sym_i64_env.SymI64Env]
  [manifest-dir : (& str)]
  [deps : (& CompilerPkgDeps)]) : bool
  (let
    [n : i64 (ast.ast-decl-list-len imported-decls)]
    (for [i (iterator.range 0 n)]
      (match (ast.ast-decl-list-ref-borrowed imported-decls i)
        [(Module mod-id)
          (let
            [prov-id : i64
              (ast.ast-decl-path-list-provenance-id
                imported-paths
                i
                cbi.compiler-builtin-id-fix-empty)]
            (when
              (compiler-load-package-import-identity-taken?
                prov-id
                (Some mod-id)
                seen
                true
                manifest-dir
                deps)
              (return true)))]
        [_ unit]))
    false))

(define (compiler-load-package-dependency-source-options
  [state : (& CompilerLoadSessionState)]
  [settings : (& CompilerPkgSettings)]
  [directory : (& str)]
  [fallback-roots : (& svec.Vec)]
  [fallback-cfgs : sym_i64_env.SymI64Env]) : CompilerLoadPackageSourceOptions
  (match (& (array-ref state.package-graph-inputs 0))
    [(Absent)
      (CompilerLoadPackageSourceOptions
        fallback-cfgs
        (svec.clone-vec fallback-roots))]
    [(Present target base roots disable-debug)
      (CompilerLoadPackageSourceOptions
        (compiler-pkg-dependency-cfgs
          settings
          (target_cfg.clone-compiler-target-cfg target)
          (compiler-load-session-package-profile state)
          (cfg_core.compiler-cfg-snapshot-to-env base)
          disable-debug)
        (compiler-pkg-merge-stdlib-roots
          settings
          directory
          (target_cfg.clone-compiler-target-cfg target)
          roots
          (& state.invocation-paths)))]))

(define (compiler-load-package-force-source-import
  [resolved : String]
  [resolved-id : i64]
  [seen : sym_i64_env.SymI64Env]
  [stdlib-roots : (& svec.Vec)]
  [expected-module : ast.AstMaybeModuleName]
  [cfgs : sym_i64_env.SymI64Env]
  [module-id-fallback : String]
  [source-module-fallback : (& str)]) : ResultCompilerLoadPackageDepImport
  (match (compiler-load-discover-manifest (& (string.copy resolved)))
    [(CompilerLoadNoPath)
      (Err (compiler-load-package-entry-manifest-missing resolved))]
    [(CompilerLoadSomePath manifest-path)
      (match (compiler-load-read-manifest (& manifest-path))
        [(Err diag) (Err diag)]
        [(Ok manifest)
          (let
            [dep-dir : String (compiler-load-dirname manifest-path)]
            [effective : CompilerLoadPackageSourceOptions
              (compiler-load-package-dependency-source-options
                (& compiler-load-active-session-state)
                (& manifest.settings)
                (& dep-dir)
                stdlib-roots
                cfgs)]
            (match (compiler-load-package-file-with-paths-and-roots-expect-cache-current-fallback
              resolved
              resolved-id
              seen
              (& effective.stdlib-roots)
              expected-module
              true
              (& dep-dir)
              (&
                (compiler-load-dirname
                  (&
                    (compiler-load-join-root-path
                      (string.copy dep-dir)
                      (string.copy (& manifest.entry))))))
              (& manifest.deps)
              effective.cfgs
              true
              module-id-fallback
              (string.copy source-module-fallback)
              -1)
              [(Ok decls paths modules next-seen)
                (ResultCompilerLoadPackageDepImport.Ok
                  decls
                  paths
                  modules
                  next-seen
                  -1)]
              [(Err diag) (Err diag)]))])]))

(define (compiler-load-package-dependency-import!
  [resolved : String]
  [resolved-id : i64]
  [seen : sym_i64_env.SymI64Env]
  [stdlib-roots : (& svec.Vec)]
  [expected-module : ast.AstMaybeModuleName]
  [cfgs : sym_i64_env.SymI64Env]
  [module-id-fallback : String]
  [source-module-fallback : (& str)]
  [pools : ast.AstNodePoolContext]) : ResultCompilerLoadPackageDepImport
  (let
    [force-source : bool
      (compiler-load-session-state-dependency-tlci-force-source?
        (& compiler-load-active-session-state))]
    (if force-source
      (compiler-load-package-force-source-import
        resolved
        resolved-id
        seen
        stdlib-roots
        expected-module
        cfgs
        module-id-fallback
        source-module-fallback)
      (match (compiler-load-package-entry-for-source (string.copy resolved))
        [(Err diag) (Err diag)]
        [(Ok entry)
          (let
            [canonical-root : String
              (compiler-load-canonical-path (& entry.manifest-dir))]
            [owned-path : String
              (compiler-load-package-owned-path
                (string.copy entry.owner)
                (& canonical-root)
                stdlib-roots
                (compiler-load-canonical-path (& resolved)))]
            (match (compiler-load-session-state-tli-hydrate-package-file!
              (& compiler-load-active-session-state)
              (& canonical-root)
              (& owned-path)
              (& module-id-fallback)
              seen
              pools)
              [(Missing)
                (let
                  [exists? : bool
                    (match (fs.try-file-kind (& resolved))
                      [(OkFsFileKind kind) (fs.file-kind-regular? kind)]
                      [_ false])]
                  (if (not exists?)
                    (Err
                      (box
                        (cdiag.compiler-diagnostic-load
                          ImportResolution
                          (cdiag.compiler-diagnostic-at-start
                            (string.copy (& resolved))
                            (str_cat.str-cat
                              "compiler-load: cannot read import "
                              resolved)))))
                    (Err
                      (box
                        (cdiag.compiler-diagnostic-package-at-start
                          CacheAdmission
                          resolved
                          (str_cat.str-cat
                            "compiler-load: missing prebuilt dependency interface (.tli) for '"
                            owned-path
                            "' in package '"
                            entry.owner
                            "'"))))))]
              [(Err diag) (Err diag)]
              [(Ok
                  imported-decls
                  imported-paths
                  imported-modules
                  import-seen
                  primary-mod-id)
                (let
                  [effective : CompilerLoadPackageSourceOptions
                    (compiler-load-package-dependency-source-options
                      (& compiler-load-active-session-state)
                      (& entry.settings)
                      (& entry.manifest-dir)
                      stdlib-roots
                      cfgs)]
                  (match (compiler-load-tli-complete-source-stdlib!
                    (& (compiler-load-serial-test-session-state))
                    (& resolved)
                    (& effective.stdlib-roots)
                    effective.cfgs
                    pools
                    imported-decls
                    imported-paths
                    imported-modules
                    import-seen)
                    [(Err diag) (Err diag)]
                    [(Ok out-decls out-paths out-modules out-seen)
                      (match (compiler-load-session-state-surface-summary-find-source
                        (& compiler-load-active-session-state)
                        resolved-id)
                        [(CompilerLoadSomeSurfaceSummary _) unit]
                        [(CompilerLoadNoSurfaceSummary)
                          (compiler-load-record-surface-summary!
                            (&
                              (compiler-load-surface-summary-from-decls
                                (& resolved)
                                resolved-id
                                (& entry.manifest-dir)
                                primary-mod-id
                                primary-mod-id
                                true
                                (not
                                  (compiler-load-no-expected-module?
                                    expected-module))
                                (& out-decls))))])
                      (ResultCompilerLoadPackageDepImport.Ok
                        out-decls
                        out-paths
                        out-modules
                        out-seen
                        primary-mod-id)]))]))]))))

(define (compiler-load-package-expand-include
  [kind : CompilerLoadIncludeKind]
  [site : (& ast.AstDeclList)]
  [importer-path : String]
  [include-path : String]
  [name : i64]
  [stdlib-roots : (& svec.Vec)]
  [manifest-dir : String]
  [deps : (& CompilerPkgDeps)]) : ResultCompilerLoadInclude
  (unless
    (compiler-load-pkg-import? (& include-path))
    (let
      [pools : ast.AstNodePoolContext
        (ast.ast-node-pool-context-capture-active)]
      [result
        (compiler-load-expand-include-with-pools
          kind
          site
          importer-path
          include-path
          name
          stdlib-roots
          pools)]
      (unsafe
        (ast.ast-node-pool-context-install! pools))
      (return result)))
  (match (compiler-load-resolve-pkg-import
    (string.copy include-path)
    manifest-dir
    deps)
    [(Ok resolved)
      (compiler-load-include-from-resolved
        kind
        site
        importer-path
        include-path
        resolved
        name)]
    [(ManifestError diag) (Err diag)]
    [(Err message)
      (Err
        (box
          (cdiag.compiler-diagnostic-load
            ImportResolution
            (compiler-load-include-site-diagnostic site importer-path message))))]))

(define (compiler-load-package-decls-with-module-and-roots
  [decls : (& ast.AstDeclList)]
  [importer-scan-decls : (& ast.AstDeclList)]
  [importer-path : String]
  [importer-path-id : i64]
  [importer-module : (& str)]
  [importer-module-id : i64]
  [importer-source-module : (& str)]
  [importer-source-module-id : i64]
  [seen : sym_i64_env.SymI64Env]
  [stdlib-roots : (& svec.Vec)]
  [manifest-dir : String]
  [source-root : (& str)]
  [deps : (& CompilerPkgDeps)]
  [cfgs : sym_i64_env.SymI64Env]) : ResultCompilerLoadWithPaths
  (match (ast.ast-decl-list-step decls)
    [(Nil)
      (Ok
        (ast.ast-decl-list-new)
        (ast.ast-decl-path-list-new)
        (ast.ast-decl-module-list-new)
        seen)]
    [(Cons decl rest)
      (let
        [rest : ast.AstDeclList rest]
        (match (& decl)
          [(ModuleBody target-module-id body-box)
            (let
              [target-module : String (ci.intern-str target-module-id)]
              (match (compiler-load-package-decls-with-module-and-roots
                body-box
                importer-scan-decls
                (string.copy importer-path)
                importer-path-id
                (& target-module)
                target-module-id
                (& (string.copy target-module))
                target-module-id
                seen
                stdlib-roots
                (string.copy manifest-dir)
                source-root
                deps
                cfgs)
                [(Ok body-decls body-paths body-modules body-seen)
                  (match (compiler-load-package-decls-with-module-and-roots
                    (& rest)
                    importer-scan-decls
                    (string.copy importer-path)
                    importer-path-id
                    importer-module
                    importer-module-id
                    importer-source-module
                    importer-source-module-id
                    body-seen
                    stdlib-roots
                    manifest-dir
                    source-root
                    deps
                    cfgs)
                    [(Ok rest-decls rest-paths rest-modules rest-seen)
                      (Ok
                        (compiler-load-decl-list-prepend
                          (& (ast.ast-decl-module-id target-module-id))
                          (compiler-load-decl-list-append-onto
                            (& body-decls)
                            (&
                              (compiler-load-decl-list-prepend
                                (&
                                  (ast.ast-decl-module-id
                                    importer-source-module-id))
                                rest-decls))))
                        (ast.ast-decl-path-list-prepend-builder-with-owner-and-provenance-id
                          (string.copy importer-path)
                          target-module-id
                          importer-path-id
                          (compiler-load-decl-path-list-append-onto
                            (& body-paths)
                            (ast.ast-decl-path-list-prepend-builder-with-owner-id
                              importer-path
                              importer-path-id
                              rest-paths)))
                        (ast.ast-decl-module-list-prepend-builder-id
                          target-module-id
                          (compiler-load-decl-module-list-append-onto
                            (& body-modules)
                            (&
                              (ast.ast-decl-module-list-prepend-builder-id
                                importer-module-id
                                rest-modules))))
                        rest-seen)]
                    [(Err diag) (Err diag)])]
                [(Err diag) (Err diag)]))]
          [(Import decl-meta (Spec kind import-path expected-module alias span))
            (if (compiler-load-macro-import-kind? kind)
              (match (compiler-load-package-decls-with-module-and-roots
                (& rest)
                importer-scan-decls
                (string.copy importer-path)
                importer-path-id
                importer-module
                importer-module-id
                (& (string.copy importer-source-module))
                importer-source-module-id
                seen
                stdlib-roots
                (string.copy manifest-dir)
                source-root
                deps
                cfgs)
                [(Ok rest-decls rest-paths rest-modules rest-seen)
                  (Ok
                    (compiler-load-decl-list-prepend-from-source
                      (& decl)
                      decls
                      rest-decls)
                    (ast.ast-decl-path-list-prepend-builder-with-owner-id
                      (string.copy importer-path)
                      importer-path-id
                      rest-paths)
                    (ast.ast-decl-module-list-prepend-builder-id
                      importer-module-id
                      rest-modules)
                    rest-seen)]
                [(Err diag) (Err diag)])
              (match (compiler-load-resolved-import-beside-importer
                (compiler-load-resolve-package-import-spec-classified
                  (owned_view.compiler-owned-shared-view importer-path)
                  kind
                  (string.copy import-path)
                  expected-module
                  alias
                  stdlib-roots
                  (owned_view.compiler-owned-shared-view manifest-dir)
                  deps)
                (& importer-path)
                source-root
                stdlib-roots)
                [(Ok import)
                  (let
                    [resolved : String import.resolved]
                    [kind : ast.AstImportKind import.kind]
                    [import-path : String import.module-name]
                    [expected-module : ast.AstMaybeModuleName
                      import.expected-module]
                    [alias : ast.AstMaybeImportAlias import.alias]
                    [resolved-id : i64 (compiler-load-source-path-id resolved)]
                    [package-externs : bool
                      (compiler-load-package-import-externs?
                        kind
                        (& (string.copy import-path))
                        expected-module
                        deps)]
                    [source-expected-module : ast.AstMaybeModuleName
                      (compiler-load-package-source-expected-module
                        kind
                        expected-module
                        package-externs)]
                    [fallback : String
                      (compiler-load-canonical-module-id-from-import
                        kind
                        (string.copy import-path)
                        (& (string.copy resolved)))]
                    [source-fallback : String
                      (compiler-load-canonical-source-module-from-import
                        kind
                        (string.copy import-path)
                        (& (string.copy resolved))
                        expected-module
                        (& (string.copy importer-source-module)))]
                    [tli-hit : bool
                      (and
                        (not package-externs)
                        (compiler-load-string-prefix-at?
                          (& import-path)
                          "stdlib."
                          0)
                        (compiler-load-tli-has-module? (& import-path)))]
                    [preload-candidate : bool
                      (and
                        (not tli-hit)
                        (not package-externs)
                        (compiler-load-lazy-import-preload-candidate?
                          (& (string.copy importer-path))
                          kind
                          alias))]
                    [preload-pools : ast.AstNodePoolContext
                      (ast.ast-node-pool-context-capture-active)]
                    [preload-demand : CompilerLoadLazyAliasDemand
                      (compiler-load-lazy-import-preload-demand
                        preload-candidate
                        alias
                        importer-scan-decls
                        preload-pools)]
                    [preload-summary-needed : bool
                      (and
                        preload-candidate
                        (not
                          (or preload-demand.qualified preload-demand.unknown)))]
                    [_preload-summary : unit
                      (if preload-summary-needed
                        (compiler-load-lazy-import-preload-summary-with-pools
                          (& (string.copy resolved))
                          resolved-id
                          stdlib-roots
                          expected-module
                          (& (string.copy manifest-dir))
                          cfgs
                          preload-pools)
                        unit)]
                    [preload-skip : bool
                      (if preload-summary-needed
                        (compiler-load-lazy-import-skip?
                          (& (string.copy importer-path))
                          kind
                          (& (string.copy resolved))
                          resolved-id
                          expected-module
                          alias
                          importer-scan-decls
                          preload-pools
                          preload-demand
                          stdlib-roots)
                        false)]
                    [dep-tli-mod-id : i64 -1]
                    [partial-mark : i64
                      (compiler-load-session-state-partial-count
                        (& compiler-load-active-session-state))]
                    (match (compiler-load-partial-imported-here
                      partial-mark
                      (& importer-path)
                      span
                      (cond
                        [preload-skip
                          (ResultCompilerLoadWithPaths.Ok
                            (ast.ast-decl-list-new)
                            (ast.ast-decl-path-list-new)
                            (ast.ast-decl-module-list-new)
                            seen)]
                        [tli-hit
                          (compiler-load-session-state-tli-hydrate-module!
                            (& (compiler-load-serial-test-session-state))
                            (& import-path)
                            seen
                            stdlib-roots
                            cfgs
                            preload-pools)]
                        [package-externs
                          (match (compiler-load-package-dependency-import!
                            (string.copy resolved)
                            resolved-id
                            seen
                            stdlib-roots
                            source-expected-module
                            cfgs
                            (string.copy fallback)
                            (& (string.copy fallback))
                            preload-pools)
                            [(Ok d p m s mod-id)
                              (set! dep-tli-mod-id mod-id)
                              (ResultCompilerLoadWithPaths.Ok d p m s)]
                            [(Err diag) (ResultCompilerLoadWithPaths.Err diag)])]
                        [else
                          (compiler-load-package-file-with-paths-and-roots-expect-cache-current-fallback
                            (string.copy resolved)
                            resolved-id
                            seen
                            stdlib-roots
                            expected-module
                            true
                            (& (string.copy manifest-dir))
                            source-root
                            deps
                            cfgs
                            true
                            (string.copy fallback)
                            (string.copy source-fallback)
                            (if (string.eq
                              source-fallback
                              importer-source-module)
                              importer-source-module-id
                              -1))]))
                      [(Ok
                          imported-decls
                          imported-paths
                          imported-modules
                          import-seen)
                        (let
                          [lazy-skip : bool preload-skip]
                          [after-import-seen : sym_i64_env.SymI64Env
                            (if lazy-skip
                              seen
                              import-seen)]
                          [validated-module : ast.AstMaybeModuleName
                            (cond
                              [(>= dep-tli-mod-id 0) (Some dep-tli-mod-id)]
                              [tli-hit expected-module]
                              [else
                                (compiler-load-after-import-expected-module
                                  (& compiler-load-active-session-state)
                                  resolved-id
                                  kind
                                  expected-module
                                  alias
                                  (& imported-decls))])]
                          (when
                            (or
                              (compiler-load-package-import-identity-taken?
                                resolved-id
                                validated-module
                                seen
                                package-externs
                                (& manifest-dir)
                                deps)
                              (and
                                package-externs
                                (compiler-load-imported-closure-identity-taken?
                                  (& imported-decls)
                                  (& imported-paths)
                                  seen
                                  (& manifest-dir)
                                  deps)))
                            (return
                              (Err
                                (box
                                  (cdiag.compiler-diagnostic-load
                                    AmbiguousImport
                                    (cdiag.compiler-diagnostic-from-ast-span
                                      importer-path
                                      (ast.clone-ast-source-span span)
                                      "compiler-load: import has the module identity of another loaded source; declare a distinct module in one of them"))))))
                          (when
                            (not
                              (or
                                (compiler-load-expected-module-seen?
                                  seen
                                  validated-module)
                                (compiler-load-selected-item-present-or-pending?
                                  kind
                                  validated-module
                                  (& imported-decls))
                                ;; A failed import may have dropped it.
                                (>
                                  (compiler-load-session-state-partial-count
                                    (& compiler-load-active-session-state))
                                  0)))
                            (return
                              (Err
                                (box
                                  (cdiag.compiler-diagnostic-load
                                    SelectedItem
                                    (cdiag.compiler-diagnostic-from-ast-span
                                      importer-path
                                      (ast.clone-ast-source-span span)
                                      (compiler-load-missing-selected-item-message
                                        import-path
                                        kind)))))))
                          (match (compiler-load-package-decls-with-module-and-roots
                            (& rest)
                            importer-scan-decls
                            (owned_view.compiler-owned-shared-view
                              importer-path)
                            importer-path-id
                            importer-module
                            importer-module-id
                            importer-source-module
                            importer-source-module-id
                            after-import-seen
                            stdlib-roots
                            manifest-dir
                            source-root
                            deps
                            cfgs)
                            [(Ok rest-decls rest-paths rest-modules rest-seen)
                              (let
                                [after-import-expected : ast.AstMaybeModuleName
                                  validated-module]
                                [after-import-alias : ast.AstMaybeImportAlias
                                  (compiler-load-after-import-alias
                                    (& compiler-load-active-session-state)
                                    resolved-id
                                    kind
                                    expected-module
                                    alias
                                    (& imported-decls))]
                                (if lazy-skip
                                  (begin
                                    (compiler-load-lazy-import-record-skip!)
                                    (Ok
                                      (compiler-load-decls-after-import
                                        kind
                                        resolved
                                        after-import-expected
                                        after-import-alias
                                        (ast.clone-ast-source-span span)
                                        importer-source-module
                                        importer-source-module-id
                                        decls
                                        (& (ast.ast-decl-list-new))
                                        rest-decls)
                                      (compiler-load-paths-after-import
                                        importer-path
                                        importer-path-id
                                        importer-path-id
                                        after-import-alias
                                        (& (ast.ast-decl-list-new))
                                        rest-paths)
                                      (let
                                        [bound-8 (ast.ast-decl-list-new)]
                                        (compiler-load-modules-after-import
                                          importer-module-id
                                          after-import-alias
                                          bound-8
                                          rest-modules))
                                      rest-seen))
                                  (let
                                    [after-decls : ast.AstDeclList
                                      (compiler-load-decls-after-import
                                        kind
                                        resolved
                                        after-import-expected
                                        after-import-alias
                                        (ast.clone-ast-source-span span)
                                        importer-source-module
                                        importer-source-module-id
                                        decls
                                        (& imported-decls)
                                        rest-decls)]
                                    [after-paths : ast.AstDeclPathList
                                      (compiler-load-paths-after-import
                                        importer-path
                                        importer-path-id
                                        importer-path-id
                                        after-import-alias
                                        (& imported-decls)
                                        rest-paths)]
                                    [after-modules : ast.AstDeclModuleList
                                      (compiler-load-modules-after-import
                                        importer-module-id
                                        after-import-alias
                                        imported-decls
                                        rest-modules)]
                                    (Ok
                                      (compiler-load-decl-list-append-onto
                                        (& imported-decls)
                                        (& after-decls))
                                      (compiler-load-decl-path-list-append-onto
                                        (& imported-paths)
                                        after-paths)
                                      (compiler-load-decl-module-list-append-onto
                                        (& imported-modules)
                                        (& after-modules))
                                      rest-seen))))]
                            [(Err diag) (Err diag)]))]
                      [(Err diag)
                        (if (compiler-load-session-state-partial-report-missing-import?
                          (& compiler-load-active-session-state)
                          (or tli-hit package-externs)
                          (& importer-path)
                          (ast.clone-ast-source-span span)
                          (& resolved))
                          (compiler-load-package-decls-with-module-and-roots
                            (& rest)
                            importer-scan-decls
                            (string.copy importer-path)
                            importer-path-id
                            importer-module
                            importer-module-id
                            (& (string.copy importer-source-module))
                            importer-source-module-id
                            seen
                            stdlib-roots
                            (string.copy manifest-dir)
                            source-root
                            deps
                            cfgs)
                          (Err diag))]))]
                [(ManifestError diag)
                  (Err
                    (box
                      (cdiag.compiler-diagnostic-with-secondary-if-new
                        (__tl-box-place diag)
                        (&
                          (cdiag.CompilerDiagnosticSpan
                            (string.copy (& importer-path))
                            (ast.ast-source-span-start-line
                              (ast.clone-ast-source-span span))
                            (ast.ast-source-span-start-col
                              (ast.clone-ast-source-span span))
                            (ast.ast-source-span-end-line
                              (ast.clone-ast-source-span span))
                            (ast.ast-source-span-end-col
                              (ast.clone-ast-source-span span))))
                        (& (cdiag.CompilerDiagnosticSomeString "imported here")))))]
                [(Err message)
                  (compiler-load-session-state-partial-report-import!
                    (& compiler-load-active-session-state)
                    (& importer-path)
                    (ast.clone-ast-source-span span)
                    ImportResolution
                    message)
                  (compiler-load-package-decls-with-module-and-roots
                    (& rest)
                    importer-scan-decls
                    (string.copy importer-path)
                    importer-path-id
                    importer-module
                    importer-module-id
                    (& (string.copy importer-source-module))
                    importer-source-module-id
                    seen
                    stdlib-roots
                    (string.copy manifest-dir)
                    source-root
                    deps
                    cfgs)]))]
          [(IncludeStr name include-path)
            (let
              [expanded
                (try
                  (compiler-load-package-expand-include
                    RuntimeString
                    decls
                    (string.copy importer-path)
                    (string.copy include-path)
                    name
                    stdlib-roots
                    (string.copy manifest-dir)
                    deps))]
              (compiler-load-prepend-include
                RuntimeString
                (& expanded)
                decls
                (string.copy importer-path)
                importer-path-id
                importer-path-id
                importer-module-id
                (compiler-load-package-decls-with-module-and-roots
                  (& rest)
                  importer-scan-decls
                  (string.copy importer-path)
                  importer-path-id
                  importer-module
                  importer-module-id
                  (& (string.copy importer-source-module))
                  importer-source-module-id
                  seen
                  stdlib-roots
                  (string.copy manifest-dir)
                  source-root
                  deps
                  cfgs)))]
          [(IncludeStrComptime name include-path)
            (let
              [expanded
                (try
                  (compiler-load-package-expand-include
                    ComptimeString
                    decls
                    (string.copy importer-path)
                    (string.copy include-path)
                    name
                    stdlib-roots
                    (string.copy manifest-dir)
                    deps))]
              (compiler-load-prepend-include
                ComptimeString
                (& expanded)
                decls
                (string.copy importer-path)
                importer-path-id
                importer-path-id
                importer-module-id
                (compiler-load-package-decls-with-module-and-roots
                  (& rest)
                  importer-scan-decls
                  (string.copy importer-path)
                  importer-path-id
                  importer-module
                  importer-module-id
                  (& (string.copy importer-source-module))
                  importer-source-module-id
                  seen
                  stdlib-roots
                  (string.copy manifest-dir)
                  source-root
                  deps
                  cfgs)))]
          [(IncludeStrLzss name include-path)
            (let
              [expanded
                (try
                  (compiler-load-package-expand-include
                    LzssString
                    decls
                    (string.copy importer-path)
                    (string.copy include-path)
                    name
                    stdlib-roots
                    (string.copy manifest-dir)
                    deps))]
              (compiler-load-prepend-include
                LzssString
                (& expanded)
                decls
                (string.copy importer-path)
                importer-path-id
                importer-path-id
                importer-module-id
                (compiler-load-package-decls-with-module-and-roots
                  (& rest)
                  importer-scan-decls
                  (string.copy importer-path)
                  importer-path-id
                  importer-module
                  importer-module-id
                  (& (string.copy importer-source-module))
                  importer-source-module-id
                  seen
                  stdlib-roots
                  (string.copy manifest-dir)
                  source-root
                  deps
                  cfgs)))]
          [(IncludeBin name include-path)
            (let
              [expanded
                (try
                  (compiler-load-package-expand-include
                    Binary
                    decls
                    (string.copy importer-path)
                    (string.copy include-path)
                    name
                    stdlib-roots
                    (string.copy manifest-dir)
                    deps))]
              (compiler-load-prepend-include
                Binary
                (& expanded)
                decls
                (string.copy importer-path)
                importer-path-id
                importer-path-id
                importer-module-id
                (compiler-load-package-decls-with-module-and-roots
                  (& rest)
                  importer-scan-decls
                  (string.copy importer-path)
                  importer-path-id
                  importer-module
                  importer-module-id
                  (& (string.copy importer-source-module))
                  importer-source-module-id
                  seen
                  stdlib-roots
                  (string.copy manifest-dir)
                  source-root
                  deps
                  cfgs)))]
          [_
            (match (compiler-load-package-decls-with-module-and-roots
              (& rest)
              importer-scan-decls
              (string.copy importer-path)
              importer-path-id
              importer-module
              importer-module-id
              (& (string.copy importer-source-module))
              importer-source-module-id
              seen
              stdlib-roots
              (string.copy manifest-dir)
              source-root
              deps
              cfgs)
              [(Ok rest-decls rest-paths rest-modules rest-seen)
                (Ok
                  (compiler-load-decl-list-prepend-from-source
                    (& decl)
                    decls
                    rest-decls)
                  (ast.ast-decl-path-list-prepend-builder-with-owner-id
                    (string.copy importer-path)
                    importer-path-id
                    rest-paths)
                  (ast.ast-decl-module-list-prepend-builder-id
                    importer-module-id
                    rest-modules)
                  rest-seen)]
              [(Err diag) (Err diag)])]))]))

;; The package walker's shared parse: into the active pools, reaching the
;; session state as the walker does, borrowed only to look up and record.
(define (compiler-load-package-parse-shared
  [serve : bool]
  [cache-current : bool]
  [kind : CompilerLoadProgramSourceKind]
  [path : (& str)]
  [path-id : i64]
  [source : (& str)]
  [cfgs : sym_i64_env.SymI64Env]
  [consumer : (& CompilerLoadParsedProgramConsumer)]
  [stdlib-roots : (& svec.Vec)]) : parser.ResultAstProgramDiagnostic
  (let
    [embedded : bool
      (match (& kind)
        [(CompilerLoadProgramEmbedded) true]
        [(CompilerLoadProgramFile) false])]
    [key : CompilerLoadProgramCacheKey
      (CompilerLoadProgramCacheKey kind path-id cfgs)]
    (match (compiler-load-session-state-parsed-program-lookup
      (& compiler-load-active-session-state)
      serve
      (& key)
      (ast.ast-node-pool-context-capture-active)
      consumer
      stdlib-roots)
      [(CompilerLoadParsedProgramReuse program)
        (parser.ResultAstProgramDiagnostic.Ok program)]
      [(CompilerLoadParsedProgramParse)
        (let
          [parsed : parser.ResultAstProgramDiagnostic
            (cond
              [(and embedded cache-current)
                (compiler-load-parse-embedded-source-diagnostic-session-id
                  (string.copy path)
                  path-id
                  source
                  cfgs)]
              [embedded
                (compiler-load-parse-source-diagnostic-escaping
                  (string.copy path)
                  source
                  cfgs)]
              [cache-current
                (compiler-load-parse-file-diagnostic-session-id
                  (string.copy path)
                  path-id
                  stdlib-roots
                  cfgs)]
              [else
                (compiler-load-parse-file-diagnostic-escaping
                  (string.copy path)
                  cfgs)])]
          (compiler-load-session-state-parsed-program-note!
            (& compiler-load-active-session-state)
            serve
            key
            (ast.ast-node-pool-context-capture-active)
            (& parsed)
            consumer
            stdlib-roots)
          parsed)])))

(define (compiler-load-package-program-with-paths-and-roots-expect-fallback
  [path : (& str)]
  [program : ast.AstProgram]
  [seen : sym_i64_env.SymI64Env]
  [stdlib-roots : (& svec.Vec)]
  [expected-module : ast.AstMaybeModuleName]
  [adopt-declared-module : bool]
  [manifest-dir : (& str)]
  [source-root : (& str)]
  [deps : (& CompilerPkgDeps)]
  [cfgs : sym_i64_env.SymI64Env]
  [module-id-fallback : String]
  [parse-identity : CompilerLoadParseIdentity]
  [source-module-fallback : String]
  [source-module-fallback-id : i64]) : ResultCompilerLoadWithPaths
  (let
    [entry-depth : i64
      (array-ref
        compiler-load-active-session-state.surface-summary-load-depth
        0)]
    [_ : unit (compiler-load-surface-summary-load-enter!)]
    [source-path-id : i64 parse-identity.source-path-id]
    [module-fallback : CompilerLoadModuleFallback
      (compiler-load-module-fallback-from-roots
        path
        stdlib-roots
        module-id-fallback
        parse-identity.module-fallback-id)]
    [stdlib-source? : bool module-fallback.stdlib-source?]
    [module-id-fallback-id : i64 module-fallback.module-id]
    [module-id-fallback : String module-fallback.module]
    [source-path : String (ci.intern-str source-path-id)]
    [loaded : ResultCompilerLoadWithPaths
      (match program
        [(Program decls-box)
          (let
            [decls : ast.AstDeclList (deref decls-box)]
            [effective-source-module-fallback : String
              (if (> (string.string-length source-module-fallback) 0)
                (owned_view.compiler-owned-shared-view source-module-fallback)
                (if stdlib-source?
                  (owned_view.compiler-owned-shared-view module-id-fallback)
                  ""))]
            [source-module : String
              (compiler-load-decls-source-module-or
                (& decls)
                (string.copy effective-source-module-fallback))]
            [source-module-id : i64
              (if (compiler-load-decl-list-has-module? decls)
                (compiler-load-decls-source-module-id (& decls))
                (if (>
                  (string.string-length effective-source-module-fallback)
                  0)
                  (if (> (string.string-length source-module-fallback) 0)
                    source-module-fallback-id
                    module-id-fallback-id)
                  cbi.compiler-builtin-id-fix-empty))]
            [load-decls : ast.AstDeclList
              (compiler-load-contextual-moduleless-decls
                (ast.ast-place-shared-view decls)
                (& (string.copy source-module))
                source-module-id)]
            (match (compiler-load-decls-module-id-with-fallback
              (string.copy source-path)
              (& decls)
              (string.copy module-id-fallback)
              module-id-fallback-id)
              [(Ok module-id module-name-id)
                (match (compiler-load-check-expected-module
                  (& (string.copy source-path))
                  (if adopt-declared-module
                    No
                    expected-module)
                  (string.copy module-id)
                  module-name-id)
                  [(Ok _ _)
                    (if (compiler-load-seen-module-contains?
                      seen
                      (& (string.copy module-id))
                      module-name-id)
                      (compiler-load-seen-module-with-paths
                        (& (string.copy source-path))
                        source-path-id
                        (& (string.copy module-id))
                        module-name-id
                        (& load-decls)
                        seen)
                      (match (compiler-load-check-dotted-import-aliases
                        (string.copy source-path)
                        (& load-decls)
                        (& (string.copy source-module)))
                        [(Ok)
                          ;; Replace a speculative lazy summary with the
                          ;; identity established by the actual load.
                          (compiler-load-surface-summary-remove-source!
                            source-path-id)
                          (compiler-load-record-surface-summary!
                            (&
                              (compiler-load-surface-summary-from-decls
                                (& (string.copy source-path))
                                source-path-id
                                (& (string.copy manifest-dir))
                                module-name-id
                                source-module-id
                                (compiler-load-decl-list-has-module? decls)
                                (not
                                  (compiler-load-no-expected-module?
                                    expected-module))
                                (& load-decls))))
                          (compiler-load-package-decls-with-module-and-roots
                            (& load-decls)
                            (&
                              (compiler-load-importer-scan-decls (& load-decls)))
                            (string.copy source-path)
                            source-path-id
                            (& (string.copy module-id))
                            module-name-id
                            (& (string.copy source-module))
                            source-module-id
                            (compiler-load-seen-module-bind
                              seen
                              (& (string.copy module-id))
                              module-name-id
                              source-path-id)
                            stdlib-roots
                            (string.copy manifest-dir)
                            source-root
                            deps
                            cfgs)]
                        [(Err diag) (Err diag)]))]
                  [(Err diag) (Err diag)])]
              [(Err diag) (Err diag)]))])]
    (compiler-load-surface-summary-load-exit!)
    (if (= entry-depth 0)
      (match (compiler-load-session-state-partial-load-exit
        (& compiler-load-active-session-state)
        loaded)
        [(Ok decls paths modules loaded-seen)
          (let
            [_
              (try
                (compiler-load-check-unqualified-import-collisions
                  source-path
                  (& decls)
                  paths))]
            (Ok decls paths modules loaded-seen))]
        [(Err diag) (Err diag)])
      loaded)))

(define (compiler-load-package-program-with-paths-and-roots-expect
  [path : (& path str)]
  [program : ast.AstProgram]
  [seen : sym_i64_env.SymI64Env]
  [stdlib-roots : (& svec.Vec)]
  [expected-module : ast.AstMaybeModuleName]
  [manifest-dir : (& str)]
  [deps : (& CompilerPkgDeps)]
  [cfgs : sym_i64_env.SymI64Env]
  [parse-identity : CompilerLoadParseIdentity]) : ResultCompilerLoadWithPaths
  (compiler-load-package-program-with-paths-and-roots-expect-fallback
    (& (string.copy path))
    program
    seen
    stdlib-roots
    expected-module
    false
    manifest-dir
    (& (compiler-load-dirname path))
    deps
    cfgs
    (compiler-load-canonical-module-id-from-path path)
    parse-identity
    ""
    cbi.compiler-builtin-id-fix-empty))

(define (compiler-load-package-file-with-paths-and-roots-expect-cache-current-fallback
  [path : String]
  [source-path-id : i64]
  [seen : sym_i64_env.SymI64Env]
  [stdlib-roots : (& svec.Vec)]
  [expected-module : ast.AstMaybeModuleName]
  [adopt-declared-module : bool]
  [manifest-dir : (& str)]
  [source-root : (& str)]
  [deps : (& CompilerPkgDeps)]
  [cfgs : sym_i64_env.SymI64Env]
  [cache-current : bool]
  [module-id-fallback : String]
  [source-module-fallback : String]
  [source-module-fallback-id-hint : i64]) : ResultCompilerLoadWithPaths
  (let
    [parse-cfgs : sym_i64_env.SymI64Env cfgs]
    [parse-identity : CompilerLoadParseIdentity
      (CompilerLoadParseIdentity
        source-path-id
        (compiler-load-module-fallback-id-for-parse
          (& (string.copy module-id-fallback))
          expected-module)
        cbi.compiler-builtin-id-fix-empty)]
    [module-id-fallback-id : i64 parse-identity.module-fallback-id]
    [source-module-fallback-id : i64
      (cond
        [(>= source-module-fallback-id-hint 0) source-module-fallback-id-hint]
        [(= (string.string-length source-module-fallback) 0)
          cbi.compiler-builtin-id-fix-empty]
        [(string.eq source-module-fallback module-id-fallback)
          module-id-fallback-id]
        [else (compiler-load-parse-context-name-id source-module-fallback)])]
    [serve : bool
      (compiler-load-session-state-parsed-programs-serve?
        (& compiler-load-active-session-state)
        cache-current)]
    [consumer : CompilerLoadParsedProgramConsumer
      (CompilerLoadParsedProgramConsumer
        true
        (string.copy path)
        seen
        (string.copy module-id-fallback)
        parse-identity.module-fallback-id)]
    (if (compiler-load-module-source-on-disk?
      (& compiler-load-active-session-state)
      (& path))
      (let
        [unconfigured-suffix : CompilerLoadMaybePath
          (compiler-load-unconfigured-stdlib-disk-suffix
            (& (compiler-load-serial-test-session-state))
            (& path))]
        [verified-suffix : CompilerLoadMaybePath (CompilerLoadNoPath)]
        [program
          (match (& unconfigured-suffix)
            [(CompilerLoadSomePath suffix)
              (match (compiler-load-parse-verified-file-diagnostic-escaping
                (string.copy path)
                suffix
                parse-cfgs)
                [(OkVerified prog ok?)
                  (when
                    ok?
                    (set!
                      verified-suffix
                      (CompilerLoadSomePath (string.copy suffix))))
                  prog]
                [(Err diag)
                  (try
                    (match (compiler-load-session-try-read-source-text (& path))
                      [(OkIoString source)
                        (let
                          [pools : ast.AstNodePoolContext
                            (ast.ast-node-pool-context-capture-active)]
                          [recovered : parser.ResultAstProgramDiagnostic
                            (compiler-load-session-state-recover-source-program
                              (& compiler-load-active-session-state)
                              (& path)
                              (& source)
                              diag
                              parse-cfgs
                              pools)]
                          (unsafe
                            (ast.ast-node-pool-context-install! pools))
                          recovered)]
                      [(ErrIoString _)
                        (parser.ResultAstProgramDiagnostic.Err diag)]))])]
            [(CompilerLoadNoPath)
              (try
                (match (compiler-load-package-parse-shared
                  serve
                  cache-current
                  CompilerLoadProgramFile
                  (& path)
                  source-path-id
                  (& "")
                  parse-cfgs
                  (& consumer)
                  stdlib-roots)
                  [(Ok program) (parser.ResultAstProgramDiagnostic.Ok program)]
                  [(Err failure)
                    (match (compiler-load-session-try-read-source-text (& path))
                      [(OkIoString source)
                        ;; Publish the recovered nodes as the escaping parse does.
                        (let
                          [pools : ast.AstNodePoolContext
                            (ast.ast-node-pool-context-capture-active)]
                          [recovered : parser.ResultAstProgramDiagnostic
                            (compiler-load-session-state-recover-source-program
                              (& compiler-load-active-session-state)
                              (& path)
                              (& source)
                              failure
                              parse-cfgs
                              pools)]
                          (unsafe
                            (ast.ast-node-pool-context-install! pools))
                          recovered)]
                      [(ErrIoString _)
                        (parser.ResultAstProgramDiagnostic.Err failure)])]))])]
        [loaded : ResultCompilerLoadWithPaths
          (compiler-load-package-program-with-paths-and-roots-expect-fallback
            (& (string.copy path))
            program
            seen
            stdlib-roots
            expected-module
            adopt-declared-module
            (& (string.copy manifest-dir))
            source-root
            deps
            parse-cfgs
            (string.copy module-id-fallback)
            parse-identity
            (string.copy source-module-fallback)
            source-module-fallback-id)]
        (compiler-load-stamp-verified-stdlib-disk-result-id
          (& (compiler-load-serial-test-session-state))
          loaded
          source-path-id
          (& path)
          (& verified-suffix)))
      (match (compiler-load-embedded-stdlib-source-for-path
        (& (string.copy path)))
        [(CompilerEmbeddedStdlibSomeSource source)
          (let
            [program
              (try
                (begin
                  (compiler-load-note-embedded-module! (& (string.copy path)))
                  (match (compiler-load-package-parse-shared
                    serve
                    cache-current
                    CompilerLoadProgramEmbedded
                    (& path)
                    source-path-id
                    (& source)
                    parse-cfgs
                    (& consumer)
                    stdlib-roots)
                    [(Ok program)
                      (parser.ResultAstProgramDiagnostic.Ok program)]
                    [(Err failure)
                      (let
                        [pools : ast.AstNodePoolContext
                          (ast.ast-node-pool-context-capture-active)]
                        [recovered : parser.ResultAstProgramDiagnostic
                          (compiler-load-session-state-recover-source-program
                            (& compiler-load-active-session-state)
                            (& path)
                            (& source)
                            failure
                            parse-cfgs
                            pools)]
                        (unsafe
                          (ast.ast-node-pool-context-install! pools))
                        recovered)])))]
            (compiler-load-stamp-result-provenance-id
              (compiler-load-package-program-with-paths-and-roots-expect-fallback
                (& (string.copy path))
                program
                seen
                stdlib-roots
                expected-module
                adopt-declared-module
                (& (string.copy manifest-dir))
                source-root
                deps
                parse-cfgs
                (string.copy module-id-fallback)
                parse-identity
                (string.copy source-module-fallback)
                source-module-fallback-id)
              source-path-id
              (& path)
              (& (compiler-load-embedded-stdlib-provenance-path (& path)))))]
        [(CompilerEmbeddedStdlibNoSource)
          (Err (compiler-load-source-read-diagnostic path))]))))

(define (compiler-load-package-file-with-paths-and-roots-expect-cache-current
  [path : (& str)]
  [seen : sym_i64_env.SymI64Env]
  [stdlib-roots : (& svec.Vec)]
  [expected-module : ast.AstMaybeModuleName]
  [manifest-dir : (& str)]
  [deps : (& CompilerPkgDeps)]
  [cfgs : sym_i64_env.SymI64Env]
  [cache-current : bool]) : ResultCompilerLoadWithPaths
  (compiler-load-package-file-with-paths-and-roots-expect-cache-current-fallback
    (string.copy path)
    (compiler-load-source-path-id path)
    seen
    stdlib-roots
    expected-module
    false
    manifest-dir
    (& (compiler-load-dirname path))
    deps
    cfgs
    cache-current
    (compiler-load-canonical-module-id-from-path path)
    ""
    cbi.compiler-builtin-id-fix-empty))

(define (compiler-load-package-file-with-paths-and-roots-expect
  [path : (& str)]
  [seen : sym_i64_env.SymI64Env]
  [stdlib-roots : (& svec.Vec)]
  [expected-module : ast.AstMaybeModuleName]
  [manifest-dir : (& str)]
  [deps : (& CompilerPkgDeps)]
  [cfgs : sym_i64_env.SymI64Env]) : ResultCompilerLoadWithPaths
  (compiler-load-package-file-with-paths-and-roots-expect-cache-current
    path
    seen
    stdlib-roots
    expected-module
    manifest-dir
    deps
    cfgs
    true))

(define (compiler-load-package-file-with-paths-and-roots-cfg
  [path : (& str)]
  [seen : sym_i64_env.SymI64Env]
  [stdlib-roots : (& svec.Vec)]
  [manifest-dir : (& str)]
  [deps : (& CompilerPkgDeps)]
  [cfgs : sym_i64_env.SymI64Env]) : ResultCompilerLoadWithPaths
  (compiler-load-package-file-with-paths-and-roots-expect
    path
    seen
    stdlib-roots
    No
    manifest-dir
    deps
    cfgs))

(define (compiler-load-package-entry-file-with-paths-and-roots-cfg
  [path : (& str)]
  [seen : sym_i64_env.SymI64Env]
  [stdlib-roots : (& svec.Vec)]
  [manifest-dir : (& str)]
  [deps : (& CompilerPkgDeps)]
  [cfgs : sym_i64_env.SymI64Env]) : ResultCompilerLoadWithPaths
  (compiler-load-package-file-with-paths-and-roots-expect-cache-current
    path
    seen
    stdlib-roots
    No
    manifest-dir
    deps
    cfgs
    false))

(define (compiler-load-package-stdlib-prelude-source-with-roots-cfg
  [path : (& str)]
  [source : (& str)]
  [seen : sym_i64_env.SymI64Env]
  [stdlib-roots : (& svec.Vec)]
  [manifest-dir : (& str)]
  [deps : (& CompilerPkgDeps)]
  [cfgs : sym_i64_env.SymI64Env]) : ResultCompilerLoadWithPaths
  (let
    [parse-cfgs : sym_i64_env.SymI64Env cfgs]
    [parse-identity : CompilerLoadParseIdentity
      (compiler-load-parse-identity
        (& (string.copy path))
        (& (compiler-load-canonical-module-id-from-path path))
        No)]
    [program
      (try
        (compiler-load-parse-source-diagnostic-escaping
          (string.copy path)
          source
          parse-cfgs))]
    (compiler-load-package-program-with-paths-and-roots-expect
      path
      program
      seen
      stdlib-roots
      No
      manifest-dir
      deps
      parse-cfgs
      parse-identity)))

(define (compiler-load-package-stdlib-prelude-file-with-roots-cfg
  [path : (& str)]
  [seen : sym_i64_env.SymI64Env]
  [stdlib-roots : (& svec.Vec)]
  [manifest-dir : (& str)]
  [deps : (& CompilerPkgDeps)]
  [cfgs : sym_i64_env.SymI64Env]) : ResultCompilerLoadWithPaths
  (compiler-load-session-state-note-configured-stdlib-roots!
    (& (compiler-load-serial-test-session-state))
    stdlib-roots)
  ;; A prebuilt stdlib module hydrates the same way for packages and single
  ;; files; loading its source as well would declare it twice.
  (when
    (and
      (compiler-load-tli-active?)
      (compiler-load-tli-has-module?
        (& (compiler-load-canonical-module-id-from-path path))))
    (return
      (compiler-load-stdlib-prelude-file-with-roots-cfg
        path
        seen
        stdlib-roots
        cfgs)))
  (let
    [suffix : String (compiler-load-stdlib-suffix path)]
    (match (compiler-load-resolve-stdlib-root
      (& (string.copy suffix))
      stdlib-roots)
      [(RootFound source-path)
        (compiler-load-note-embedded-equivalent-if-matching!
          suffix
          (& (string.copy source-path)))
        (compiler-load-note-prelude-load-result
          path
          (compiler-load-stamp-result-provenance
            (compiler-load-package-stdlib-prelude-source-with-roots-cfg
              (& (string.copy path))
              (&
                (match (compiler-load-session-try-read-source-text
                  (& source-path))
                  [(OkIoString text) text]
                  [(ErrIoString _)
                    (return
                      (Err
                        (compiler-load-source-read-diagnostic (& source-path))))]))
              seen
              stdlib-roots
              (& (string.copy manifest-dir))
              deps
              cfgs)
            path
            (& source-path)))]
      [(RootProbeFailed source-path)
        (Err (compiler-load-source-read-diagnostic (& source-path)))]
      [(RootAbsent)
        (match (compiler-load-embedded-stdlib-source suffix)
          [(CompilerEmbeddedStdlibSomeSource source)
            (compiler-load-note-embedded-module! (& (string.copy path)))
            (compiler-load-session-note-embedded-stdlib-source!)
            (compiler-load-stamp-result-provenance
              (compiler-load-package-stdlib-prelude-source-with-roots-cfg
                (& (string.copy path))
                (& source)
                seen
                stdlib-roots
                (& (string.copy manifest-dir))
                deps
                cfgs)
              path
              (& (compiler-load-embedded-stdlib-provenance-path path)))]
          [(CompilerEmbeddedStdlibNoSource)
            (cfg
              test
              (compiler-load-session-state-note-stdlib-root!
                (& compiler-load-active-session-state)
                "stdlib"))
            (compiler-load-package-file-with-paths-and-roots-cfg
              path
              seen
              stdlib-roots
              manifest-dir
              deps
              cfgs)])])))

(define (compiler-load-package-core-macro-prelude-with-roots-cfg
  [seen : sym_i64_env.SymI64Env]
  [stdlib-roots : (& svec.Vec)]
  [manifest-dir : (& str)]
  [deps : (& CompilerPkgDeps)]
  [cfgs : sym_i64_env.SymI64Env]) : ResultCompilerLoadWithPaths
  (compiler-load-append-root-module-marker
    (compiler-load-package-stdlib-prelude-file-with-roots-cfg
      (& (string.copy (& compiler-load-core-macro-prelude-path)))
      seen
      stdlib-roots
      manifest-dir
      deps
      cfgs)))

(define (compiler-load-package-entry-with-runtime-cfg
  [input-path : (& str)]
  [source : CompilerLoadMaybeString]
  [stdlib-roots : (& svec.Vec)]
  [manifest-dir : (& str)]
  [deps : (& CompilerPkgDeps)]
  [emit-entry : bool]
  [cfgs : sym_i64_env.SymI64Env]) : ResultCompilerLoadWithPaths
  ;; A package load keeps the invocation directory as its local tree.
  (compiler-load-set-local-stdlib-tree! "")
  (if emit-entry
    (match (compiler-load-package-stdlib-prelude-file-with-roots-cfg
      (& (string.copy (& compiler-load-runtime-prelude-path)))
      (sym_i64_env.sym-i64-empty)
      stdlib-roots
      (& (string.copy manifest-dir))
      deps
      cfgs)
      [(Ok runtime-decls runtime-paths runtime-modules runtime-seen)
        (match (compiler-load-package-core-macro-prelude-with-roots-cfg
          runtime-seen
          stdlib-roots
          (& (string.copy manifest-dir))
          deps
          cfgs)
          [(Ok macro-decls macro-paths macro-modules prelude-seen)
            (match (match source
              [(CompilerLoadNoString)
                (compiler-load-package-entry-file-with-paths-and-roots-cfg
                  input-path
                  prelude-seen
                  stdlib-roots
                  manifest-dir
                  deps
                  cfgs)]
              [(CompilerLoadSomeString text)
                (compiler-load-package-stdlib-prelude-source-with-roots-cfg
                  input-path
                  (& text)
                  prelude-seen
                  stdlib-roots
                  manifest-dir
                  deps
                  cfgs)])
              [(Ok entry-decls entry-paths entry-modules seen)
                (Ok
                  (compiler-load-decl-list-append
                    (&
                      (compiler-load-decl-list-append
                        (& runtime-decls)
                        (& macro-decls)))
                    (& entry-decls))
                  (compiler-load-decl-path-list-append
                    (&
                      (compiler-load-decl-path-list-append
                        (& runtime-paths)
                        (& macro-paths)))
                    (& entry-paths))
                  (compiler-load-decl-module-list-append
                    (&
                      (compiler-load-decl-module-list-append
                        (& runtime-modules)
                        (& macro-modules)))
                    (& entry-modules))
                  seen)]
              [(Err diag) (Err diag)])]
          [(Err diag) (Err diag)])]
      [(Err diag) (Err diag)])
    (match (compiler-load-package-core-macro-prelude-with-roots-cfg
      (sym_i64_env.sym-i64-empty)
      stdlib-roots
      (& (string.copy manifest-dir))
      deps
      cfgs)
      [(Ok prelude-decls prelude-paths prelude-modules prelude-seen)
        (match (compiler-load-package-entry-file-with-paths-and-roots-cfg
          input-path
          prelude-seen
          stdlib-roots
          manifest-dir
          deps
          cfgs)
          [(Ok entry-decls entry-paths entry-modules seen)
            (Ok
              (compiler-load-decl-list-append (& prelude-decls) (& entry-decls))
              (compiler-load-decl-path-list-append
                (& prelude-paths)
                (& entry-paths))
              (compiler-load-decl-module-list-append
                (& prelude-modules)
                (& entry-modules))
              seen)]
          [(Err diag) (Err diag)])]
      [(Err diag) (Err diag)])))

(define (compiler-load-package-file-with-runtime-cfg
  [input-path : (& str)]
  [stdlib-roots : (& svec.Vec)]
  [manifest-dir : (& str)]
  [deps : (& CompilerPkgDeps)]
  [emit-entry : bool]
  [cfgs : sym_i64_env.SymI64Env]) : ResultCompilerLoadWithPaths
  (compiler-load-package-entry-with-runtime-cfg
    input-path
    CompilerLoadNoString
    stdlib-roots
    manifest-dir
    deps
    emit-entry
    cfgs))

(define (compiler-load-test-mkdir-direct [path : (& str)]) : bool
  (match (fs.try-mkdir-if-missing path)
    [(OkIoUnit) true]
    [(ErrIoUnit _) false]))

(define (compiler-load-test-mkdir [path : (& str)]) : bool
  (if (compiler-load-string-prefix-at? path "target/" 0)
    (and
      (compiler-load-test-mkdir-direct "target")
      (compiler-load-test-mkdir-direct path))
    (compiler-load-test-mkdir-direct path)))

;: --- typelisp.pkg manifest parser --------------------------------------------
;: Parse a `typelisp.pkg` manifest, an S-expression of the form
;:   (package (name "...") (version "...") (kind "bin") (entry "...")
;:            (dependencies (alias "path") ...))
;: into a structured value. Reuses the selfhost reader (`lex` + `result`)
;: instead of a
;: bespoke manifest tokenizer.
;: A parsed dependency: an import alias, its package-root path, and its
;: activation by dependency context and target.
(defstruct CompilerPkgDep
  (alias String)
  (path String)
  (activation package_dep_core.PackageDepActivation))

(clone_gen.gen-clone CompilerPkgDep)

;: Alias->path dependency list from a parsed manifest, in manifest order.
(defstruct CompilerPkgDepList
  (slots (__tl_dyn-array CompilerPkgDep))
  (len i64))

;: Package dependencies preserve manifest order for deterministic builds while
;: indexing aliases for duplicate detection and `pkg:<alias>/...` resolution.
(defstruct CompilerPkgDeps
  (ordered CompilerPkgDepList))

;: Package artifact kind: binary executable or static library.
(defenum CompilerPkgKind
  (CompilerPkgKindBin)
  (CompilerPkgKindLib))

(clone_gen.gen-clone CompilerPkgKind)

;: A parsed `typelisp.pkg` manifest.
;: One link scope's native inputs: ordered libraries, search paths, and raw
;: linker arguments. Order within each list is preserved from the manifest.
(defstruct CompilerPkgLinkSet
  (libraries fs.FsStringVector)
  (search-paths fs.FsStringVector)
  (args fs.FsStringVector))

;: Parsed `(link ...)` manifest section. `all` applies to every target; `linux`
;: and `windows` add per-target inputs. Empty lists mean the field was omitted.
(defstruct CompilerPkgLink
  (all CompilerPkgLinkSet)
  (linux CompilerPkgLinkSet)
  (windows CompilerPkgLinkSet))

(defenum ResultCompilerPkgLink
  (:must-use)
  (Ok CompilerPkgLink)
  (Err String))

;: Internal: a parsed list of `link` field string values, or a diagnostic.
(defenum ResultPkgStrVec
  (:must-use)
  (Ok fs.FsStringVector)
  (Err String))

(defstruct CompilerPkgOverrides
  (lint lint_decls.Vec)
  (cfgs svec.Vec)
  (stdlib-roots svec.Vec)
  (opt-level i64)
  (debug bool)
  (has-debug bool)
  (backend-mode cli_option.CliBackendMode)
  (has-backend-mode bool))

(defstruct CompilerPkgSettings
  (target target_cfg.CompilerTargetCfg)
  (has-target bool)
  (project CompilerPkgOverrides)
  (dev CompilerPkgOverrides)
  (release CompilerPkgOverrides)
  (linux CompilerPkgOverrides)
  (windows CompilerPkgOverrides))

(defstruct ResolvedCompilerValues
  (target target_cfg.CompilerTargetCfg)
  (backend-mode cli_option.CliBackendMode)
  (opt-level i64)
  (stdlib-roots svec.Vec)
  (cfgs svec.Vec)
  (debug bool)
  (profile pkg_profile.PackageProfile))

(define (resolved-compiler-field-count) : i64
  (comptime (struct-field-count (type ResolvedCompilerValues))))

(defenum ResolvedCompilerField
  (Target)
  (BackendMode)
  (OptLevel)
  (StdlibRoots)
  (Cfg)
  (Debug)
  (Profile))

(defstruct ResolvedCompilerEffects
  (name String)
  (discovery bool)
  (frontend bool)
  (runtime-lower bool)
  (runtime-optimize bool)
  (runtime-codegen bool)
  (tlci-catalog bool)
  (artifact-lookup bool))

;; Stdlib roots affect ordered discovery. The frontend consumes discovery as
;; a child. Profile selects the artifact location once its values are resolved.
(define (resolved-compiler-field-effects [field : ResolvedCompilerField]) : ResolvedCompilerEffects
  (match field
    [(Target)
      (ResolvedCompilerEffects "target" false true true false true false true)]
    [(BackendMode)
      (ResolvedCompilerEffects
        "backend-mode"
        false
        false
        true
        false
        true
        true
        false)]
    [(OptLevel)
      (ResolvedCompilerEffects
        "opt-level"
        false
        false
        true
        true
        true
        false
        false)]
    [(StdlibRoots)
      (ResolvedCompilerEffects
        "stdlib-roots"
        true
        false
        false
        false
        false
        false
        false)]
    ;; The closed-executable-image predicate also selects machine outlining
    ;; on applicable emission routes.
    [(Cfg)
      (ResolvedCompilerEffects "cfgs" false true false false true false false)]
    [(Debug)
      (ResolvedCompilerEffects "debug" false true true true true false false)]
    [(Profile)
      (ResolvedCompilerEffects
        "profile"
        false
        false
        false
        false
        false
        false
        true)]))

(defenum ResolvedCompilerOrigin
  (Builtin)
  (OptimizationDefault)
  (ManifestProject)
  (ManifestProfile)
  (ManifestTarget)
  (GraphTarget)
  (Environment)
  (Invocation))

(clone_gen.gen-clone ResolvedCompilerOrigin)

(import (vector.vector ResolvedCompilerOrigin core) as config_origins)

(defstruct ResolvedCompilerOrigins
  (manifest-directory String)
  (target ResolvedCompilerOrigin)
  (backend-mode ResolvedCompilerOrigin)
  (opt-level ResolvedCompilerOrigin)
  (stdlib-roots config_origins.Vec)
  (cfgs config_origins.Vec)
  (debug ResolvedCompilerOrigin)
  (profile ResolvedCompilerOrigin))

(defstruct ResolvedCompilerConfig
  (values ResolvedCompilerValues)
  (stdlib-bindings svec.Vec)
  (origins ResolvedCompilerOrigins))

(define (compiler-resolved-target-cfg-conflict
  [values : (& ResolvedCompilerValues)]) : target_cfg.CompilerTargetCfgConflict
  (target_cfg.compiler-target-cfg-conflict
    (target_cfg.clone-compiler-target-cfg (& values.target))
    (& values.cfgs)))

(define (compiler-package-target-cfg-diagnostic
  [path : (& str)]
  [alias : String]
  [target : target_cfg.CompilerTargetCfg]
  [required-target : target_cfg.CompilerTargetCfg])
  (:cold) : cdiag.CompilerDiagnostic
  (cdiag.compiler-diagnostic-package-at-start
    ManifestValidation
    (string.copy path)
    (target_cfg.compiler-target-cfg-conflict-message
      alias
      target
      required-target)))

(define (resolved-compiler-origin-reason [origin : (& ResolvedCompilerOrigin)]) : String
  (match origin
    [(Builtin) "compiler default"]
    [(OptimizationDefault)
      "backend inferred from the effective optimization level"]
    [(ManifestProject) "package-wide manifest setting"]
    [(ManifestProfile) "selected manifest profile"]
    [(ManifestTarget) "selected manifest target section"]
    [(GraphTarget) "root package selected the dependency graph target"]
    [(Environment) "TYPELISP_STDLIB_ROOT fallback"]
    [(Invocation) "explicit invocation option"]))

(defenum ResultResolvedCompilerOrigin
  (:must-use)
  (Ok ResolvedCompilerOrigin)
  (Err String))

(define (resolved-compiler-origin-from-reason [reason : (& str)]) : ResultResolvedCompilerOrigin
  (let
    [tags : (Array ResolvedCompilerOrigin 8)
      (array
        Builtin
        OptimizationDefault
        ManifestProject
        ManifestProfile
        ManifestTarget
        GraphTarget
        Environment
        Invocation)]
    (for [i (iterator.range 0 (array-length tags))]
      (let
        [tag : ResolvedCompilerOrigin (array-ref tags i)]
        (when
          (string.eq reason (resolved-compiler-origin-reason tag))
          (return (Ok tag)))))
    (Err "build: invalid compiler origin in worker configuration")))

;; Effective cfgs are a set. Stdlib roots are searched in order.
(define (resolved-compiler-values-equal?
  [left : (& ResolvedCompilerValues)]
  [right : (& ResolvedCompilerValues)]) : bool
  (and
    (string.eq
      (cli_option.cli-option-target-name
        (target_cfg.clone-compiler-target-cfg (& left.target)))
      (cli_option.cli-option-target-name
        (target_cfg.clone-compiler-target-cfg (& right.target))))
    (string.eq
      (cli_option.cli-option-backend-mode-name
        (cli_option.clone-cli-backend-mode (& left.backend-mode)))
      (cli_option.cli-option-backend-mode-name
        (cli_option.clone-cli-backend-mode (& right.backend-mode))))
    (= left.opt-level right.opt-level)
    (svec.eq-vec (& left.stdlib-roots) (& right.stdlib-roots))
    (= (svec.len (& left.cfgs)) (svec.len (& right.cfgs)))
    (all? [index (iterator.range 0 (svec.len (& left.cfgs)))]
      (svec.contains? (& right.cfgs) (& (svec.get (& left.cfgs) index ""))))
    (= left.debug right.debug)
    (=
      (pkg_profile.package-profile-release? (& left.profile))
      (pkg_profile.package-profile-release? (& right.profile)))))

(defenum ResultCompilerPkgField
  (:must-use)
  (Ok)
  (Err (Box cdiag.CompilerDiagnostic)))

(defenum ResultCompilerPkgOverrides
  (:must-use)
  (Ok CompilerPkgOverrides)
  (Err (Box cdiag.CompilerDiagnostic)))

(defenum ResultCompilerPkgTarget
  (:must-use)
  (Ok target_cfg.CompilerTargetCfg)
  (Err (Box cdiag.CompilerDiagnostic)))

(defenum ResultCompilerPkgStringList
  (:must-use)
  (Ok svec.Vec)
  (Err (Box cdiag.CompilerDiagnostic)))

(define (compiler-pkg-unread-lock) : package_edit.ResultPackageLockSnapshot
  (Err "package lock input was not admitted"))

(defstruct CompilerPkgManifest
  (name String)
  (version String)
  (kind CompilerPkgKind)
  (entry String)
  (deps CompilerPkgDeps)
  (link CompilerPkgLink)
  (settings CompilerPkgSettings)
  (source-digest String)
  (source-text String)
  (entry-boundary String)
  (lock-input package_edit.ResultPackageLockSnapshot))

(defenum CompilerCapturedManifest
  (Admitted CompilerPkgManifest)
  (Rejected String (Box cdiag.CompilerDiagnostic) String bool))

(defstruct CompilerPackageManifestInput
  (path String)
  (value CompilerCapturedManifest))

(define (clone-compiler-pkg-overrides [source : (& CompilerPkgOverrides)]) : CompilerPkgOverrides
  (CompilerPkgOverrides
    (lint_schema.clone-declarations (& source.lint))
    (svec.clone-vec (& source.cfgs))
    (svec.clone-vec (& source.stdlib-roots))
    source.opt-level
    source.debug
    source.has-debug
    (cli_option.clone-cli-backend-mode (& source.backend-mode))
    source.has-backend-mode))

(define (clone-compiler-pkg-manifest [source : (& CompilerPkgManifest)]) : CompilerPkgManifest
  (CompilerPkgManifest
    (string.copy (& source.name))
    (string.copy (& source.version))
    (clone-compiler-pkg-kind (& source.kind))
    (string.copy (& source.entry))
    (clone-compiler-pkg-deps (& source.deps))
    (clone-compiler-pkg-link (& source.link))
    (CompilerPkgSettings
      (target_cfg.clone-compiler-target-cfg (& source.settings.target))
      source.settings.has-target
      (clone-compiler-pkg-overrides (& source.settings.project))
      (clone-compiler-pkg-overrides (& source.settings.dev))
      (clone-compiler-pkg-overrides (& source.settings.release))
      (clone-compiler-pkg-overrides (& source.settings.linux))
      (clone-compiler-pkg-overrides (& source.settings.windows)))
    (string.copy (& source.source-digest))
    (string.copy (& source.source-text))
    (string.copy (& source.entry-boundary))
    (package_edit.package-edit-clone-lock (& source.lock-input))))

(define (clone-compiler-package-manifest-input
  [input : (& CompilerPackageManifestInput)]) : CompilerPackageManifestInput
  (CompilerPackageManifestInput
    (string.copy (& input.path))
    (match (& input.value)
      [(Admitted manifest) (Admitted (clone-compiler-pkg-manifest manifest))]
      [(Rejected alias diag rendered present)
        (Rejected
          (string.copy alias)
          (box (cdiag.clone-compiler-diagnostic (& (deref diag))))
          (string.copy rendered)
          present)])))

(define (compiler-package-manifest-input
  [path : (& str)]
  [manifest : (& CompilerPkgManifest)]) : CompilerPackageManifestInput
  (CompilerPackageManifestInput
    (compiler-load-canonical-path path)
    (Admitted (clone-compiler-pkg-manifest manifest))))

(import (vector.vector CompilerPackageManifestInput core) as manifest_inputs)

(defstruct CompilerPackageManifestInputs
  (items manifest_inputs.Vec))

(define (compiler-package-manifest-inputs-empty) : CompilerPackageManifestInputs
  (CompilerPackageManifestInputs (manifest_inputs.new)))

(define (compiler-package-manifest-inputs-add!
  [inputs : (&mut CompilerPackageManifestInputs)]
  [input : CompilerPackageManifestInput]) : unit
  (manifest_inputs.push-ref! (&mut inputs.items) input))

(define (compiler-package-manifest-input-array
  [inputs : (& CompilerPackageManifestInputs)]
  [path : (& str)]
  [manifest : (& CompilerPkgManifest)]) : (__tl_dyn-array
    CompilerPackageManifestInput)
  (let
    [count : i64 (manifest_inputs.len (& inputs.items))]
    [out : (__tl_dyn-array CompilerPackageManifestInput)
      (__tl_make-array CompilerPackageManifestInput (+ count 1))]
    (set! (array-ref out 0) (compiler-package-manifest-input path manifest))
    (for [index (iterator.range 0 count)]
      (set!
        (array-ref out (+ index 1))
        (clone-compiler-package-manifest-input
          (& (array-ref inputs.items.slots index)))))
    out))

;; Library packages are leaves. Remote dependencies first acquire a confined
;; checkout through the lock resolver. Local source fallbacks can be admitted
;; alongside the root before submitting any compiler work.
(define (compiler-package-acquire-local-manifests
  [path : (& str)]
  [manifest : (& CompilerPkgManifest)]) : (__tl_dyn-array
    CompilerPackageManifestInput)
  (let
    [directory : String (compiler-load-dirname path)]
    [inputs : CompilerPackageManifestInputs
      (compiler-package-manifest-inputs-empty)]
    (for [index
      (iterator.range 0 (compiler-pkg-dep-list-count (& manifest.deps.ordered)))]
      (let
        [dep : CompilerPkgDep
          (compiler-pkg-dep-list-at (& manifest.deps.ordered) index)]
        (unless
          (compiler-load-github-dependency-path? (& dep.path))
          (let
            [dep-path : String
              (compiler-load-normalize-path
                (compiler-load-join-root-path
                  (compiler-load-join-root-path
                    (string.copy (& directory))
                    dep.path)
                  "typelisp.pkg"))]
            (compiler-package-manifest-inputs-add!
              (&mut inputs)
              (compiler-load-capture-manifest-input (& dep-path) (& dep.alias)))))))
    (compiler-package-manifest-input-array (& inputs) path manifest)))

;: Parse result: the manifest or a legacy string diagnostic.
(defenum ResultCompilerPkgManifest
  (:must-use)
  (Ok CompilerPkgManifest)
  (Err String))

;: Source-facing parse result: the manifest or a path/span-bearing diagnostic.
(defenum ResultCompilerPkgManifestDiagnostic
  (:must-use)
  (Ok CompilerPkgManifest)
  (Err (Box cdiag.CompilerDiagnostic)))

;: Internal: a single extracted string field value, or a diagnostic.
(defenum ResultPkgString
  (:must-use)
  (Ok String)
  (Err String))

;: Internal: a parsed package kind, or a diagnostic.
(defenum ResultCompilerPkgKind
  (:must-use)
  (Ok CompilerPkgKind)
  (Err String))

;: Internal: parsed dependencies, or a diagnostic.
(defenum ResultCompilerPkgDeps
  (:must-use)
  (Ok CompilerPkgDeps)
  (Err (Box cdiag.CompilerDiagnostic)))

;: First normal package dependency carried by a manifest, when present.
;: The dedicated result keeps package-edge policy separate from native
;: `(link ...)` metadata.
(defenum CompilerPkgMaybeDependency
  (NoDependency)
  (Dependency CompilerPkgDep))

;: Count the dependencies in a parsed list.
(define (compiler-pkg-dep-list-count [deps : (& deps CompilerPkgDepList)]) : i64
  deps.len)

(define (compiler-pkg-dep-list-at
  [deps : (& deps CompilerPkgDepList)]
  [index : i64]) : CompilerPkgDep
  (clone-compiler-pkg-dep (& (array-ref deps.slots index))))

(define (compiler-pkg-dep-list-empty) : CompilerPkgDepList
  (CompilerPkgDepList (__tl_make-array CompilerPkgDep 0) 0))

(define (compiler-pkg-dep-list-copy-into
  [dst : (&mut dst (__tl_dyn-array CompilerPkgDep))]
  [src : (& src CompilerPkgDepList)]
  [dst-offset : i64]) : unit
  (let
    [n : i64 src.len]
    (for [index (iterator.range 0 n)]
      (set!
        (array-ref dst (+ dst-offset index))
        (clone-compiler-pkg-dep (& (array-ref src.slots index)))))))

(define (clone-compiler-pkg-dep-list [source : (& CompilerPkgDepList)]) : CompilerPkgDepList
  (let
    [count : i64 source.len]
    [slots : (__tl_dyn-array CompilerPkgDep)
      (__tl_make-array CompilerPkgDep count)]
    (compiler-pkg-dep-list-copy-into (&mut slots) source 0)
    (CompilerPkgDepList slots count)))

(define (clone-compiler-pkg-deps [source : (& CompilerPkgDeps)]) : CompilerPkgDeps
  (CompilerPkgDeps (clone-compiler-pkg-dep-list (& source.ordered))))

;: Append `dep`. Every push right-sizes a fresh array, so callers that keep
;: extending the same list from several branches never share a buffer.
(define (compiler-pkg-dep-list-push
  [deps : (& CompilerPkgDepList)]
  [dep : CompilerPkgDep]) : CompilerPkgDepList
  (let
    [n : i64 (compiler-pkg-dep-list-count deps)]
    [slots : (__tl_dyn-array CompilerPkgDep)
      (__tl_make-array CompilerPkgDep (+ n 1))]
    (compiler-pkg-dep-list-copy-into (&mut slots) deps 0)
    (set! (array-ref slots n) dep)
    (CompilerPkgDepList slots (+ n 1))))

;: Prepend `dep`, right-sizing a fresh array like `compiler-pkg-dep-list-push`.
(define (compiler-pkg-dep-list-cons
  [dep : CompilerPkgDep]
  [deps : (& CompilerPkgDepList)]) : CompilerPkgDepList
  (let
    [n : i64 (compiler-pkg-dep-list-count deps)]
    [slots : (__tl_dyn-array CompilerPkgDep)
      (__tl_make-array CompilerPkgDep (+ n 1))]
    (set! (array-ref slots 0) dep)
    (compiler-pkg-dep-list-copy-into (&mut slots) deps 1)
    (CompilerPkgDepList slots (+ n 1))))

(define (compiler-pkg-deps-empty) : CompilerPkgDeps
  (CompilerPkgDeps (compiler-pkg-dep-list-empty)))

(define (compiler-pkg-deps-list [deps : CompilerPkgDeps]) : CompilerPkgDepList
  deps.ordered)

(define (compiler-pkg-deps-count [deps : (& deps CompilerPkgDeps)]) : i64
  deps.ordered.len)

;: Return the first normal dependency of a library package. Binary package
;: dependencies and dependency-free libraries intentionally return none.
(define (compiler-pkg-manifest-first-library-dependency
  [manifest : (& manifest CompilerPkgManifest)]) : CompilerPkgMaybeDependency
  (match manifest.kind
    [(CompilerPkgKindBin) (NoDependency)]
    [(CompilerPkgKindLib)
      (let
        [deps : (& manifest CompilerPkgDepList) (& manifest.deps.ordered)]
        (for [index (iterator.range 0 (compiler-pkg-dep-list-count deps))]
          (let
            [dep : CompilerPkgDep (compiler-pkg-dep-list-at deps index)]
            (unless dep.activation.test-only (return (Dependency dep)))))
        (NoDependency))]))

;: The normal declarations of an acquired package. Its test-only
;: declarations belong to its own validation and never reach a consumer.
(define (compiler-pkg-deps-normal [deps : (& CompilerPkgDeps)]) : CompilerPkgDeps
  (let
    [out : CompilerPkgDepList (compiler-pkg-dep-list-empty)]
    (for [index
      (iterator.range 0 (compiler-pkg-dep-list-count (& deps.ordered)))]
      (let
        [dep : CompilerPkgDep (compiler-pkg-dep-list-at (& deps.ordered) index)]
        (unless
          dep.activation.test-only
          (set! out (compiler-pkg-dep-list-push (& out) dep)))))
    (CompilerPkgDeps out)))

;: Explain the dependency-free library invariant and its supported
;: composition/native-link alternatives.
(define (compiler-pkg-library-dependency-message
  [package-name : String]
  [alias : String])
  (:cold) : String
  (str_cat.str-cat
    "library package `"
    package-name
    "` cannot declare normal dependency `"
    (string.copy alias)
    "`; declare `"
    alias
    "` directly in the consuming application, remove or combine the library dependency, or use `link` for native libraries"))

(define (compiler-pkg-deps-alias-seen?
  [deps : (& CompilerPkgDeps)]
  [target-alias : String]) : bool
  (let
    [ordered : CompilerPkgDepList
      (compiler-pkg-deps-list
        (owned_view.compiler-owned-reference-shared-view deps))]
    (for [index (iterator.range 0 (compiler-pkg-dep-list-count ordered))]
      (let
        [dep : CompilerPkgDep (compiler-pkg-dep-list-at ordered index)]
        (when (string.eq dep.alias target-alias) (return true))))
    false))

(define (compiler-pkg-deps-cons
  [alias : String]
  [path : String]
  [tail : (& CompilerPkgDeps)]) : CompilerPkgDeps
  (CompilerPkgDeps
    (compiler-pkg-dep-list-cons
      (CompilerPkgDep
        alias
        path
        (package_dep_core.package-dep-activation-default))
      (&
        (compiler-pkg-deps-list
          (owned_view.compiler-owned-reference-shared-view tail))))))

(define (compiler-pkg-deps-from-list [deps : CompilerPkgDepList]) : CompilerPkgDeps
  (CompilerPkgDeps deps))

(define (compiler-load-package-name-char? [c : char]) : bool
  (let
    [code : i64 (cast c : i64)]
    (or
      (and (>= code 48) (<= code 57))
      (and (>= code 65) (<= code 90))
      (and (>= code 97) (<= code 122))
      (= code 45)
      (= code 95))))

(define (compiler-load-package-token-valid? [value : (& str)]) : bool
  (let
    [n : i64 (string.string-length value)]
    [i : i64 0]
    [ok : bool (> n 0)]
    (while ok
      (if (< i n)
        (if (compiler-load-package-name-char? (string.string-ref value i))
          (+= i 1)
          (set! ok false))
        (set! ok false)))
    (= i n)))

(define (compiler-load-github-component-char? [c : char]) : bool
  (or (compiler-load-package-name-char? c) (= c '.')))

(define (compiler-load-github-component-valid? [value : (& str)]) : bool
  (let
    [n : i64 (string.string-length value)]
    [i : i64 0]
    [ok : bool (> n 0)]
    (while ok
      (if (< i n)
        (if (compiler-load-github-component-char? (string.string-ref value i))
          (+= i 1)
          (set! ok false))
        (set! ok false)))
    (= i n)))

(define (compiler-load-github-dependency-path? [path : (& str)]) : bool
  (compiler-load-string-prefix-at? path "https://github.com/" 0))

(define (compiler-load-github-pin-kind-valid? [kind : String]) : bool
  (or (string.eq kind "rev") (string.eq kind "tag") (string.eq kind "branch")))

(define (compiler-load-github-address-body [address : String]) : String
  (if (compiler-load-string-prefix-at? address "github.com/" 0)
    (string.substring address 11 (- (string.string-length address) 11))
    address))

(define (compiler-load-github-address-error [alias : String])
  (:cold) : ResultPkgString
  (Err
    (str_cat.str-cat
      "manifest dependency `"
      alias
      "` github address must be `owner/repo` or `github.com/owner/repo`")))

(define (compiler-load-normalize-github-address
  [alias : String]
  [address : String]
  [pin-kind : String]
  [pin-value : String]) : ResultPkgString
  (let
    [body : String (compiler-load-github-address-body address)]
    [body-len : i64 (string.string-length body)]
    [slash : i64 (compiler-load-slash-index-from body body-len)]
    (if (or (< slash 1) (>= slash (- body-len 1)))
      (compiler-load-github-address-error alias)
      (let
        [owner : String (string.substring body 0 slash)]
        [repo : String
          (string.substring body (+ slash 1) (- body-len (+ slash 1)))]
        (cond
          [(>=
              (compiler-load-slash-index-from repo (string.string-length repo))
              0)
            (compiler-load-github-address-error alias)]
          [(not (compiler-load-github-component-valid? (& (string.copy owner))))
            (compiler-load-github-address-error alias)]
          [(not (compiler-load-github-component-valid? (& (string.copy repo))))
            (compiler-load-github-address-error alias)]
          [else
            (Ok
              (str_cat.str-cat
                "https://github.com/"
                owner
                "/"
                repo
                ".git#"
                pin-kind
                "="
                pin-value))])))))

(define (compiler-load-normal-relative-entry? [path : (& str)]) : bool
  (compiler-load-safe-relative? path))

(define (compiler-load-symbol-text [name-id : ci.InternSyntaxId]) : String
  (reader.symbol-text-for-syntax-id name-id))

;; Manifest values outlive the reader's persistent intern arena because package
;; builds reset compiler state between inline-test phases. Materialize stored
;; values in the caller's arena without creating another intern entry.
(define (compiler-load-manifest-owned-intern-text [text-id : ci.InternId]) : String
  (let
    [text : String (ci.intern-id-str text-id)]
    (string.copy (& text))))

(define (compiler-load-manifest-owned-syntax-text [text-id : ci.InternSyntaxId]) : String
  (let
    [text : String (ci.intern-syntax-id-text text-id)]
    (string.copy (& text))))

;: Extract a single `"value"` from a field tail `("value")`.
(define (compiler-load-manifest-string-value
  [ftail : (& program (Slice reader.SpannedSexpr))]
  [fname : String]) : ResultPkgString
  (match ftail
    [(slice (Str val-id _))
      (Ok (compiler-load-manifest-owned-intern-text val-id))]
    [(slice (Str _ _) & _)
      (Err
        (str_cat.str-cat
          "manifest field `"
          fname
          "` takes a single string value"))]
    [_
      (Err
        (str_cat.str-cat "manifest field `" fname "` must have a string value"))]))

(define (compiler-load-manifest-github-pin
  [alias : String]
  [address : String]
  [pin-form : reader.SpannedSexpr]) : ResultPkgString
  (match (reader.sexpr-view pin-form)
    [(List (slice (Sym pin-kind _) & pin-tail))
      (if (compiler-load-github-pin-kind-valid?
        (compiler-load-symbol-text pin-kind))
        (match pin-tail
          [(slice (Str pin-value-id _))
            (let
              [pin-value : String (ci.intern-id-str pin-value-id)]
              (if (and
                (string.eq pin-value "")
                (not (string.eq (compiler-load-symbol-text pin-kind) "rev")))
                (Err
                  (str_cat.str-cat
                    "manifest dependency `"
                    alias
                    "` github pin must not be empty"))
                (compiler-load-normalize-github-address
                  alias
                  address
                  (compiler-load-symbol-text pin-kind)
                  pin-value)))]
          [_
            (Err
              (str_cat.str-cat
                "manifest dependency `"
                alias
                "` github pin must be a single string value"))])
        (Err
          (str_cat.str-cat
            "manifest dependency `"
            alias
            "` github pin must be rev, tag, or branch")))]
    [_
      (Err
        (str_cat.str-cat
          "manifest dependency `"
          alias
          "` github source requires exactly one rev, tag, or branch pin"))]))

(define (compiler-load-manifest-github-value
  [alias : String]
  [source-tail : (& program (Slice reader.SpannedSexpr))]) : ResultPkgString
  (match source-tail
    [(slice (Str address-id _) & after-address)
      (let
        [address : String (ci.intern-id-str address-id)]
        (match after-address
          [(slice pin-form)
            (compiler-load-manifest-github-pin alias address pin-form)]
          [_
            (Err
              (str_cat.str-cat
                "manifest dependency `"
                alias
                "` github source requires exactly one rev, tag, or branch pin"))]))]
    [_
      (Err
        (str_cat.str-cat
          "manifest dependency `"
          alias
          "` github source must be `(github \"owner/repo\" (rev|tag|branch \"pin\"))`"))]))

(define (compiler-load-manifest-dependency-value
  [etail : (& program (Slice reader.SpannedSexpr))]
  [alias : String]) : ResultPkgString
  (match etail
    [(slice (Str path-id _))
      (Ok (compiler-load-manifest-owned-intern-text path-id))]
    [(slice vhead)
      (match (reader.sexpr-view vhead)
        [(List (slice (Sym source-kind _) & source-tail))
          (if (string.eq (compiler-load-symbol-text source-kind) "github")
            (compiler-load-manifest-github-value alias source-tail)
            (Err
              (str_cat.str-cat
                "manifest dependency `"
                alias
                "` must be a path string or github source")))]
        [(List (slice _ & _))
          (Err
            (str_cat.str-cat
              "manifest dependency `"
              alias
              "` must be a path string or github source"))]
        [_
          (Err
            (str_cat.str-cat
              "manifest dependency `"
              alias
              "` must be a path string or github source"))])]
    [(slice _ & _)
      (Err
        (str_cat.str-cat
          "manifest dependency `"
          alias
          "` takes a single path string or github source"))]
    [_
      (Err
        (str_cat.str-cat
          "manifest dependency `"
          alias
          "` must be a path string or github source"))]))

(define (compiler-load-manifest-kind-token [val : String]) : ResultCompilerPkgKind
  (if (string.eq val "bin")
    (Ok (CompilerPkgKindBin))
    (if (or (string.eq val "staticlib") (string.eq val "lib"))
      (Ok (CompilerPkgKindLib))
      (Err "manifest field `kind` must be `bin`, `staticlib`, or `lib`"))))

(define (compiler-load-manifest-kind-value
  [ftail : (& program (Slice reader.SpannedSexpr))]) : ResultCompilerPkgKind
  (match ftail
    [(slice (Str val-id _))
      (compiler-load-manifest-kind-token (ci.intern-id-str val-id))]
    [(slice (Sym val _))
      (compiler-load-manifest-kind-token (compiler-load-symbol-text val))]
    [(slice _) (Err "manifest field `kind` must have a string or symbol value")]
    [(slice _ & _) (Err "manifest field `kind` takes a single value")]
    [_ (Err "manifest field `kind` must have a string or symbol value")]))

(define (compiler-load-manifest-parse-deps
  [path : (& str)]
  [entries : (& program (Slice reader.SpannedSexpr))]) : ResultCompilerPkgDeps
  (let
    [out : CompilerPkgDeps (compiler-pkg-deps-empty)]
    (for [index (iterator.range 0 (length entries))]
      (let
        [entry : reader.SpannedSexpr (array-ref entries index)]
        (match (reader.spanned-sexpr-view entry)
          [(List (slice (Sym alias _) & values) _)
            (let
              [name : String (compiler-load-manifest-owned-syntax-text alias)]
              [source-count : i64
                (if (> (length values) 0)
                  1
                  0)]
              [dep-path : String
                (match (compiler-load-manifest-dependency-value
                  (slice-view values 0 source-count)
                  (string.copy (& name)))
                  [(Ok value) value]
                  [(Err message)
                    (return
                      (Err
                        (compiler-load-manifest-setting-error
                          path
                          entry
                          message)))])]
              [activation : package_dep_core.PackageDepActivation
                (match (package_dep_core.package-dep-parse-activation
                  (& name)
                  (slice-view
                    values
                    source-count
                    (- (length values) source-count)))
                  [(Ok value) value]
                  [(Err message)
                    (return
                      (Err
                        (compiler-load-manifest-setting-error
                          path
                          entry
                          message)))])]
              [message : String
                (cond
                  [(string.eq name "") "dependency alias must not be empty"]
                  [(not (compiler-load-package-token-valid? (& name)))
                    "dependency alias may only contain ASCII letters, digits, '-' and '_'"]
                  [(string.eq dep-path "")
                    (str_cat.str-cat
                      "manifest dependency `"
                      (string.copy (& name))
                      "` path must not be empty")]
                  [(compiler-pkg-deps-alias-seen?
                      (& out)
                      (string.copy (& name)))
                    (str_cat.str-cat
                      "duplicate dependency alias `"
                      (string.copy (& name))
                      "`")]
                  [else ""])]
              (unless
                (string.eq message "")
                (return
                  (Err
                    (compiler-load-manifest-setting-error path entry message))))
              (set!
                out.ordered
                (compiler-pkg-dep-list-push
                  (& out.ordered)
                  (CompilerPkgDep name dep-path activation))))]
          [(List (slice _ & _) _)
            (return
              (Err
                (compiler-load-manifest-setting-error
                  path
                  entry
                  "dependency entries must start with an alias name")))]
          [_
            (return
              (Err
                (compiler-load-manifest-setting-error
                  path
                  entry
                  "dependency entries must be lists like `(alias \"path\")`")))])))
    (Ok out)))

;: An empty link scope (no libraries, search paths, or args).
(define (compiler-pkg-link-set-empty) : CompilerPkgLinkSet
  (CompilerPkgLinkSet
    (fs.string-vector-new)
    (fs.string-vector-new)
    (fs.string-vector-new)))

;: An empty `(link ...)` section (every scope empty).
(define (compiler-pkg-link-empty) : CompilerPkgLink
  (CompilerPkgLink
    (compiler-pkg-link-set-empty)
    (compiler-pkg-link-set-empty)
    (compiler-pkg-link-set-empty)))

;: Map a `link` sub-field name to its scope index, or -1 when unknown.
;: scope: 0 all-target, 1 linux, 2 windows.
(define (compiler-load-link-field-scope [fname : String]) : i64
  (cond
    [(string.eq fname "libraries") 0]
    [(string.eq fname "search-paths") 0]
    [(string.eq fname "args") 0]
    [(string.eq fname "linux-libraries") 1]
    [(string.eq fname "linux-search-paths") 1]
    [(string.eq fname "linux-args") 1]
    [(string.eq fname "windows-libraries") 2]
    [(string.eq fname "windows-search-paths") 2]
    [(string.eq fname "windows-args") 2]
    [else -1]))

;: Map a `link` sub-field name to its category index, or -1 when unknown.
;: category: 0 libraries, 1 search-paths, 2 args.
(define (compiler-load-link-field-category [fname : String]) : i64
  (cond
    [(string.eq fname "libraries") 0]
    [(string.eq fname "search-paths") 1]
    [(string.eq fname "args") 2]
    [(string.eq fname "linux-libraries") 0]
    [(string.eq fname "linux-search-paths") 1]
    [(string.eq fname "linux-args") 2]
    [(string.eq fname "windows-libraries") 0]
    [(string.eq fname "windows-search-paths") 1]
    [(string.eq fname "windows-args") 2]
    [else -1]))

;: The link scope's set for a scope index.
(define (compiler-pkg-link-scope-set [link : CompilerPkgLink] [scope : i64]) : CompilerPkgLinkSet
  (if (= scope 0)
    link.all
    (if (= scope 1)
      link.linux
      link.windows)))

;: Return `link` with the given scope's set replaced.
(define (compiler-pkg-link-replace-scope
  [link : CompilerPkgLink]
  [scope : i64]
  [set : CompilerPkgLinkSet]) : CompilerPkgLink
  (if (= scope 0)
    (begin
      (set! link.all set)
      link)
    (if (= scope 1)
      (begin
        (set! link.linux set)
        link)
      (begin
        (set! link.windows set)
        link))))

;: The category's value list within a link scope set.
(define (compiler-pkg-link-set-category [set : CompilerPkgLinkSet] [cat : i64]) : fs.FsStringVector
  (if (= cat 0)
    set.libraries
    (if (= cat 1)
      set.search-paths
      set.args)))

;: Return `set` with the given category's value list replaced.
(define (compiler-pkg-link-set-replace-category
  [set : CompilerPkgLinkSet]
  [cat : i64]
  [vec : fs.FsStringVector]) : CompilerPkgLinkSet
  (if (= cat 0)
    (begin
      (set! set.libraries vec)
      set)
    (if (= cat 1)
      (begin
        (set! set.search-paths vec)
        set)
      (begin
        (set! set.args vec)
        set))))

(define (clone-compiler-pkg-link-vec [vec : (& fs.FsStringVector)]) : fs.FsStringVector
  (let
    [out : fs.FsStringVector (fs.string-vector-new)]
    [count : i64 (fs.string-vector-len vec)]
    (for [index (iterator.range 0 count)]
      (fs.string-vector-push!
        (&mut out)
        (string.copy (& (fs.string-vector-get vec index "")))))
    out))

(define (clone-compiler-pkg-link-set [set : (& CompilerPkgLinkSet)]) : CompilerPkgLinkSet
  (CompilerPkgLinkSet
    (clone-compiler-pkg-link-vec (& set.libraries))
    (clone-compiler-pkg-link-vec (& set.search-paths))
    (clone-compiler-pkg-link-vec (& set.args))))

(define (clone-compiler-pkg-link [link : (& CompilerPkgLink)]) : CompilerPkgLink
  (CompilerPkgLink
    (clone-compiler-pkg-link-set (& link.all))
    (clone-compiler-pkg-link-set (& link.linux))
    (clone-compiler-pkg-link-set (& link.windows))))

;: The value list for a (scope, category) pair.
(define (compiler-pkg-link-get-vec
  [link : (& CompilerPkgLink)]
  [scope : i64]
  [cat : i64]) : fs.FsStringVector
  (compiler-pkg-link-set-category
    (compiler-pkg-link-scope-set (clone-compiler-pkg-link link) scope)
    cat))

;: Return `link` with the (scope, category) value list replaced.
(define (compiler-pkg-link-set-vec
  [link : (& CompilerPkgLink)]
  [scope : i64]
  [cat : i64]
  [vec : (& fs.FsStringVector)]) : CompilerPkgLink
  (compiler-pkg-link-replace-scope
    (clone-compiler-pkg-link link)
    scope
    (compiler-pkg-link-set-replace-category
      (compiler-pkg-link-scope-set (clone-compiler-pkg-link link) scope)
      cat
      (clone-compiler-pkg-link-vec vec))))

;: Parse the one-or-more non-empty string values of one `link` sub-field.
(define (compiler-load-manifest-link-values
  [values : (& program (Slice reader.SpannedSexpr))]
  [fname : String]
  [acc : fs.FsStringVector]) : ResultPkgStrVec
  (match values
    [(slice)
      (if (= (fs.string-vector-len (& acc)) 0)
        (Err
          (str_cat.str-cat
            "`link` field `"
            fname
            "` requires at least one value"))
        (Ok acc))]
    [(slice (Str val-id _) & vrest)
      (let
        [val : String (ci.intern-id-str val-id)]
        (if (string.eq val "")
          (Err
            (str_cat.str-cat
              "`link` field `"
              fname
              "` values must not be empty"))
          (let
            [out : fs.FsStringVector acc]
            (fs.string-vector-push!
              (&mut out)
              (compiler-load-manifest-owned-intern-text val-id))
            (compiler-load-manifest-link-values vrest fname out))))]
    [(slice _ & _)
      (Err (str_cat.str-cat "`link` field `" fname "` values must be strings"))]))

;: Store one parsed sub-field into the accumulating link section, rejecting
;: unknown field names and a field that was already provided.
(define (compiler-load-manifest-link-store
  [acc : (& CompilerPkgLink)]
  [fname : String]
  [values : (& fs.FsStringVector)]) : ResultCompilerPkgLink
  (let
    [scope : i64 (compiler-load-link-field-scope (string.copy fname))]
    [cat : i64 (compiler-load-link-field-category (string.copy fname))]
    (if (or (< scope 0) (< cat 0))
      (Err (str_cat.str-cat "unknown `link` field `" fname "`"))
      (let
        [existing : fs.FsStringVector (compiler-pkg-link-get-vec acc scope cat)]
        (if (> (fs.string-vector-len (& existing)) 0)
          (Err (str_cat.str-cat "duplicate `link` field `" fname "`"))
          (Ok (compiler-pkg-link-set-vec acc scope cat values)))))))

(defenum ResultCompilerPkgSpannedLink
  (:must-use)
  (Ok CompilerPkgLink)
  (Err (Box cdiag.CompilerDiagnostic)))

(define (compiler-load-manifest-parse-link
  [path : (& str)]
  [entries : (& program (Slice reader.SpannedSexpr))]) : ResultCompilerPkgSpannedLink
  (let
    [out : CompilerPkgLink (compiler-pkg-link-empty)]
    (for [index (iterator.range 0 (length entries))]
      (let
        [entry : reader.SpannedSexpr (array-ref entries index)]
        (match (reader.spanned-sexpr-view entry)
          [(List (slice (Sym id _) & values) _)
            (let
              [key : String (compiler-load-symbol-text id)]
              [parsed : fs.FsStringVector
                (match (compiler-load-manifest-link-values
                  values
                  (string.copy (& key))
                  (fs.string-vector-new))
                  [(Ok list) list]
                  [(Err message)
                    (return
                      (Err
                        (compiler-load-manifest-setting-error
                          path
                          entry
                          message)))])]
              (match (compiler-load-manifest-link-store
                (& out)
                (string.copy (& key))
                (& parsed))
                [(Ok next) (set! out next)]
                [(Err message)
                  (return
                    (Err
                      (compiler-load-manifest-setting-expected
                        path
                        entry
                        message
                        (compiler-load-manifest-key-help
                          (& key)
                          "libraries search-paths args linux-libraries linux-search-paths linux-args windows-libraries windows-search-paths windows-args"))))]))]
          [(List (slice _ & _) _)
            (return
              (Err
                (compiler-load-manifest-setting-error
                  path
                  entry
                  "`link` entries must start with a field name")))]
          [_
            (return
              (Err
                (compiler-load-manifest-setting-error
                  path
                  entry
                  "`link` entries must be lists like `(libraries \"...\")`")))])))
    (Ok out)))

(define (compiler-load-manifest-default-entry [kind : CompilerPkgKind]) : String
  (match kind
    [(CompilerPkgKindBin) "src/main.tl"]
    [(CompilerPkgKindLib) "src/lib.tl"]))

(define (compiler-pkg-overrides-empty) : CompilerPkgOverrides
  (CompilerPkgOverrides
    (lint_decls.new)
    (svec.new)
    (svec.new)
    -1
    false
    false
    Sse2
    false))

(define (compiler-pkg-settings-empty) : CompilerPkgSettings
  (CompilerPkgSettings
    (target_cfg.compiler-target-cfg-host)
    false
    (compiler-pkg-overrides-empty)
    (compiler-pkg-overrides-empty)
    (compiler-pkg-overrides-empty)
    (compiler-pkg-overrides-empty)
    (compiler-pkg-overrides-empty)))

(define (compiler-pkg-graph-target
  [settings : (& CompilerPkgSettings)]
  [options : (& cli_option.CliCompileOptions)]) : target_cfg.CompilerTargetCfg
  (if (and settings.has-target (not options.has-target))
    (target_cfg.clone-compiler-target-cfg (& settings.target))
    (target_cfg.clone-compiler-target-cfg (& options.target))))

(defstruct ResolvedCompilerList
  (values svec.Vec)
  (origins config_origins.Vec))

(define (compiler-pkg-add-setting-list!
  [out : (&mut ResolvedCompilerList)]
  [seen : (&mut load_path_map.Map)]
  [values : (& svec.Vec)]
  [directory : (& str)]
  [paths : bool]
  [origin : ResolvedCompilerOrigin]) : unit
  (for [index (iterator.range 0 (svec.len values))]
    (let
      [value : String (svec.get values index "")]
      [item : String
        (if paths
          (cli_option.compiler-invocation-path (& value) directory)
          value)]
      (unless
        (load_path_map.contains-borrowed? seen (& item))
        (load_path_map.insert-ref! seen (string.copy (& item)) 1)
        (svec.push-ref! (&mut out.values) item)
        (config_origins.push-ref! (&mut out.origins) origin)))))

(define (compiler-pkg-merge-setting-lists
  [cli : (& svec.Vec)]
  [specific : (& svec.Vec)]
  [project : (& svec.Vec)]
  [directory : (& str)]
  [invocation : (& cli_option.CompilerInvocationPaths)]
  [paths : bool]) : ResolvedCompilerList
  (let
    [seen : load_path_map.Map (load_path_map.with-capacity 8)]
    [out : ResolvedCompilerList
      (ResolvedCompilerList (svec.new) (config_origins.new))]
    (compiler-pkg-add-setting-list!
      (&mut out)
      (&mut seen)
      cli
      (& invocation.cwd)
      paths
      Invocation)
    (compiler-pkg-add-setting-list!
      (&mut out)
      (&mut seen)
      specific
      directory
      paths
      ManifestTarget)
    (compiler-pkg-add-setting-list!
      (&mut out)
      (&mut seen)
      project
      directory
      paths
      ManifestProject)
    (when
      (and paths (> (string.string-length (& invocation.stdlib-fallback)) 0))
      (let
        [fallback : svec.Vec (svec.new)]
        (svec.push-ref!
          (&mut fallback)
          (string.copy (& invocation.stdlib-fallback)))
        (compiler-pkg-add-setting-list!
          (&mut out)
          (&mut seen)
          (& fallback)
          (& invocation.cwd)
          true
          Environment)))
    out))

(define (compiler-pkg-enable-cfg-list
  [base : sym_i64_env.SymI64Env]
  [names : (& svec.Vec)]) : sym_i64_env.SymI64Env
  (let
    [out : sym_i64_env.SymI64Env base]
    (for [index (iterator.range 0 (svec.len names))]
      (set!
        out
        (cfg_core.compiler-cfg-enable out (& (svec.get names index "")))))
    out))

(define (compiler-pkg-enable-manifest-cfgs
  [settings : (& CompilerPkgSettings)]
  [target : target_cfg.CompilerTargetCfg]
  [base : sym_i64_env.SymI64Env]) : sym_i64_env.SymI64Env
  (let
    [project : sym_i64_env.SymI64Env
      (compiler-pkg-enable-cfg-list base (& settings.project.cfgs))]
    (match target
      [(Linux) (compiler-pkg-enable-cfg-list project (& settings.linux.cfgs))]
      [(Windows)
        (compiler-pkg-enable-cfg-list project (& settings.windows.cfgs))])))

(define (compiler-pkg-graph-cfgs
  [target : target_cfg.CompilerTargetCfg]
  [names : (& svec.Vec)]
  [debug : bool]) : sym_i64_env.SymI64Env
  (let
    [cfgs : sym_i64_env.SymI64Env
      (target_cfg.compiler-target-cfgs
        target
        (target_cfg.compiler-target-user-cfgs names))]
    [public : sym_i64_env.SymI64Env
      (cfg_core.compiler-cfg-remove-id cfgs (ci.intern "compiler-backtrace"))]
    (if debug
      (cfg_core.compiler-cfg-enable public "compiler-backtrace")
      public)))

(define (compiler-pkg-dependency-cfgs
  [settings : (& CompilerPkgSettings)]
  [target : target_cfg.CompilerTargetCfg]
  [profile : pkg_profile.PackageProfile]
  [base : sym_i64_env.SymI64Env]
  [disable-debug : bool]) : sym_i64_env.SymI64Env
  (let
    [cfgs : sym_i64_env.SymI64Env
      (compiler-pkg-enable-manifest-cfgs settings target base)]
    [debug : bool
      (match profile
        [(Dev) settings.dev.debug]
        [(Release) settings.release.debug])]
    (cond
      [disable-debug
        (cfg_core.compiler-cfg-remove-id cfgs (ci.intern "compiler-backtrace"))]
      [debug (cfg_core.compiler-cfg-enable cfgs "compiler-backtrace")]
      [else cfgs])))

(define (compiler-pkg-merge-stdlib-roots
  [settings : (& CompilerPkgSettings)]
  [directory : (& str)]
  [target : target_cfg.CompilerTargetCfg]
  [cli : (& svec.Vec)]
  [invocation : (& cli_option.CompilerInvocationPaths)]) : svec.Vec
  (let
    [manifest-dir : String
      (cli_option.compiler-invocation-path directory (& invocation.cwd))]
    [merged : ResolvedCompilerList
      (match target
        [(Linux)
          (compiler-pkg-merge-setting-lists
            cli
            (& settings.linux.stdlib-roots)
            (& settings.project.stdlib-roots)
            (& manifest-dir)
            invocation
            true)]
        [(Windows)
          (compiler-pkg-merge-setting-lists
            cli
            (& settings.windows.stdlib-roots)
            (& settings.project.stdlib-roots)
            (& manifest-dir)
            invocation
            true)])]
    merged.values))

(define (compiler-stdlib-drive-id [path : (& str)]) : i64
  (if (fs.path-drive-qualified? path)
    (let
      [drive : i64 (cast (string.string-ref path 0) : i64)]
      (if (and (>= drive 97) (<= drive 122))
        (- drive 32)
        drive))
    0))

(define (compiler-stdlib-volume-ordinal!
  [volumes : (&mut svec.Vec)]
  [drive : i64]) : i64
  (let
    [key : String (string.int->string drive)]
    [count : i64 (svec.len volumes)]
    (for [i (iterator.range 0 count)]
      (when (string.eq (svec.get volumes i "") key) (return i)))
    (svec.push-ref! volumes key)
    count))

(define (compiler-logical-stdlib-root
  [base : (& str)]
  [binding : (& str)]
  [volumes : (&mut svec.Vec)]) : String
  ;; Compare complete path components. A parent-relative spelling distinguishes
  ;; external sibling roots without putting the checkout prefix in the value.
  (let
    [path : String (compiler-load-root-prefix (& (fs.path-normalize binding)))]
    [drive : i64 (compiler-stdlib-drive-id (& path))]
    [i : i64
      (if (and (> drive 0) (= drive (compiler-stdlib-drive-id base)))
        2
        0)]
    [common : i64 0]
    (while (and
      (< i (string.string-length base))
      (< i (string.string-length (& path)))
      (= (string.string-ref base i) (string.string-ref (& path) i)))
      (when (= (string.string-ref base i) '/') (set! common (+ i 1)))
      (+= i 1))
    (if (= common 0)
      ;; Drive letters bind external volumes on this host. Preserve their
      ;; distinct roles and the path within each volume in the ordered value.
      ;; Normalized manifest-relative paths never start with "./".
      (let
        [ordinal : i64 (compiler-stdlib-volume-ordinal! volumes drive)]
        [start : i64
          (if (> drive 0)
            3
            1)]
        [end : i64 (- (string.string-length (& path)) 1)]
        (str_cat.str-cat
          "./volume-"
          (string.int->string ordinal)
          "/"
          (if (> end start)
            (string.substring (& path) start (- end start))
            "")))
      (let
        [prefix : String ""]
        (for [j (iterator.range common (string.string-length base))]
          (when
            (= (string.string-ref base j) '/')
            (set! prefix (str_cat.str-cat prefix "../"))))
        (fs.path-normalize
          (&
            (str_cat.str-cat
              prefix
              (string.substring
                (& path)
                common
                (- (string.string-length (& path)) common)))))))))

(define (compiler-logical-stdlib-roots
  [directory : (& str)]
  [bindings : (& svec.Vec)]) : svec.Vec
  (let
    [out : svec.Vec (svec.new)]
    [volumes : svec.Vec (svec.new)]
    (when (= (svec.len bindings) 0) (return out))
    (let
      [base : String
        (compiler-load-root-prefix (& (fs.path-normalize directory)))]
      (for [i (iterator.range 0 (svec.len bindings))]
        (svec.push-ref!
          (&mut out)
          (compiler-logical-stdlib-root
            (& base)
            (& (svec.get bindings i ""))
            (&mut volumes)))))
    out))

(define (compiler-pkg-resolve-config-profile
  [settings : (& CompilerPkgSettings)]
  [directory : (& str)]
  [target : target_cfg.CompilerTargetCfg]
  [target-origin : ResolvedCompilerOrigin]
  [options : (& cli_option.CliCompileOptions)]
  [profile : (& CompilerPkgOverrides)]) : ResolvedCompilerConfig
  (let
    [opt-level : i64
      (cond
        [options.has-opt-level options.opt-level]
        [(>= profile.opt-level 0) profile.opt-level]
        [else (pkg_profile.package-profile-opt-level (& options.profile))])]
    [backend-mode : cli_option.CliBackendMode
      (cond
        [options.has-backend-mode
          (cli_option.clone-cli-backend-mode (& options.backend-mode))]
        [profile.has-backend-mode
          (cli_option.clone-cli-backend-mode (& profile.backend-mode))]
        [else
          (cli_option.cli-compile-options-backend-mode Sse2 false opt-level)])]
    [manifest-dir : String
      (cli_option.compiler-invocation-path directory (& options.paths.cwd))]
    [roots : ResolvedCompilerList
      (match target
        [(Linux)
          (compiler-pkg-merge-setting-lists
            (& options.stdlib-roots)
            (& settings.linux.stdlib-roots)
            (& settings.project.stdlib-roots)
            (& manifest-dir)
            (& options.paths)
            true)]
        [(Windows)
          (compiler-pkg-merge-setting-lists
            (& options.stdlib-roots)
            (& settings.windows.stdlib-roots)
            (& settings.project.stdlib-roots)
            (& manifest-dir)
            (& options.paths)
            true)])]
    [cfgs : ResolvedCompilerList
      (match target
        [(Linux)
          (compiler-pkg-merge-setting-lists
            (& options.cfgs)
            (& settings.linux.cfgs)
            (& settings.project.cfgs)
            (& manifest-dir)
            (& options.paths)
            false)]
        [(Windows)
          (compiler-pkg-merge-setting-lists
            (& options.cfgs)
            (& settings.windows.cfgs)
            (& settings.project.cfgs)
            (& manifest-dir)
            (& options.paths)
            false)])]
    (ResolvedCompilerConfig
      (ResolvedCompilerValues
        target
        backend-mode
        opt-level
        (compiler-logical-stdlib-roots (& manifest-dir) (& roots.values))
        cfgs.values
        (if options.has-debug
          options.debug
          profile.debug)
        (pkg_profile.clone-package-profile (& options.profile)))
      roots.values
      (ResolvedCompilerOrigins
        manifest-dir
        target-origin
        (cond
          [options.has-backend-mode Invocation]
          [profile.has-backend-mode ManifestProfile]
          [else OptimizationDefault])
        (cond
          [options.has-opt-level Invocation]
          [(>= profile.opt-level 0) ManifestProfile]
          [else Builtin])
        roots.origins
        cfgs.origins
        (cond
          [options.has-debug Invocation]
          [profile.has-debug ManifestProfile]
          [else Builtin])
        (if options.has-profile
          Invocation
          Builtin)))))

(define (compiler-pkg-resolve-config
  [settings : (& CompilerPkgSettings)]
  [directory : (& str)]
  [target : target_cfg.CompilerTargetCfg]
  [target-origin : ResolvedCompilerOrigin]
  [options : (& cli_option.CliCompileOptions)]) : ResolvedCompilerConfig
  (match options.profile
    [(Dev)
      (compiler-pkg-resolve-config-profile
        settings
        directory
        target
        target-origin
        options
        (& settings.dev))]
    [(Release)
      (compiler-pkg-resolve-config-profile
        settings
        directory
        target
        target-origin
        options
        (& settings.release))]))

(define (compiler-pkg-resolve-root-config
  [settings : (& CompilerPkgSettings)]
  [directory : (& str)]
  [options : (& cli_option.CliCompileOptions)]) : ResolvedCompilerConfig
  (compiler-pkg-resolve-config
    settings
    directory
    (compiler-pkg-graph-target settings options)
    (cond
      [options.has-target Invocation]
      [settings.has-target ManifestProject]
      [else Builtin])
    options))

(define (compiler-pkg-resolve-dependency-config
  [settings : (& CompilerPkgSettings)]
  [directory : (& str)]
  [options : (& cli_option.CliCompileOptions)]) : ResolvedCompilerConfig
  (compiler-pkg-resolve-config
    settings
    directory
    (target_cfg.clone-compiler-target-cfg (& options.target))
    (if options.has-target
      Invocation
      GraphTarget)
    options))

;; An explicit source uses its command's default optimization level and
;; its invocation-relative search paths. The value schema is shared with
;; package mode, including the origin of every active root and cfg.
(define (compiler-resolve-source-config
  [options : (& cli_option.CliCompileOptions)]) : ResolvedCompilerConfig
  (let
    [seen-roots : load_path_map.Map (load_path_map.with-capacity 8)]
    [seen-cfgs : load_path_map.Map (load_path_map.with-capacity 8)]
    [roots : ResolvedCompilerList
      (ResolvedCompilerList (svec.new) (config_origins.new))]
    [cfgs : ResolvedCompilerList
      (ResolvedCompilerList (svec.new) (config_origins.new))]
    (compiler-pkg-add-setting-list!
      (&mut roots)
      (&mut seen-roots)
      (& options.stdlib-roots)
      (& options.paths.cwd)
      true
      Invocation)
    (compiler-pkg-add-setting-list!
      (&mut cfgs)
      (&mut seen-cfgs)
      (& options.cfgs)
      ""
      false
      Invocation)
    (let
      [fallback : String (string.copy (& options.paths.stdlib-fallback))]
      (when
        (and
          (> (string.string-length (& fallback)) 0)
          (not (svec.contains? (& roots.values) (& fallback))))
        (svec.push-ref! (&mut roots.values) fallback)
        (config_origins.push-ref! (&mut roots.origins) Environment)))
    (ResolvedCompilerConfig
      (ResolvedCompilerValues
        (target_cfg.clone-compiler-target-cfg (& options.target))
        (cli_option.cli-compile-options-backend-mode
          (cli_option.clone-cli-backend-mode (& options.backend-mode))
          options.has-backend-mode
          options.opt-level)
        options.opt-level
        (compiler-logical-stdlib-roots (& options.paths.cwd) (& roots.values))
        cfgs.values
        options.debug
        (pkg_profile.clone-package-profile (& options.profile)))
      roots.values
      (ResolvedCompilerOrigins
        ""
        (if options.has-target
          Invocation
          Builtin)
        (if options.has-backend-mode
          Invocation
          OptimizationDefault)
        (if options.has-opt-level
          Invocation
          Builtin)
        roots.origins
        cfgs.origins
        (if options.has-debug
          Invocation
          Builtin)
        (if options.has-profile
          Invocation
          Builtin)))))

(define (compiler-load-manifest-diagnostic-from-span
  [kind : cdiag.CompilerPackageKind]
  [path : String]
  [span : token.SourceSpan]
  [message : String])
  (:cold) : cdiag.CompilerDiagnostic
  (cdiag.compiler-diagnostic-package
    kind
    (cdiag.compiler-diagnostic-from-span path span message)))

(define (compiler-load-manifest-setting-error
  [path : (& str)]
  [field : reader.SpannedSexpr]
  [message : String]) : (Box cdiag.CompilerDiagnostic)
  (box
    (compiler-load-manifest-diagnostic-from-span
      ManifestValidation
      (string.copy path)
      (reader.spanned-sexpr-span field)
      message)))

(define (compiler-load-manifest-setting-expected
  [path : (& str)]
  [field : reader.SpannedSexpr]
  [message : String]
  [help : String]) : (Box cdiag.CompilerDiagnostic)
  (let
    [diag : cdiag.CompilerDiagnostic
      (compiler-load-manifest-diagnostic-from-span
        ManifestValidation
        (string.copy path)
        (reader.spanned-sexpr-span field)
        message)]
    (box (cdiag.compiler-diagnostic-with-help (& diag) help))))

(define (compiler-load-manifest-setting-duplicate
  [path : (& str)]
  [field : reader.SpannedSexpr]
  [key : String]) : (Box cdiag.CompilerDiagnostic)
  (compiler-load-manifest-setting-error
    path
    field
    (str_cat.str-cat "duplicate manifest field `" key "`")))

;; A single insertion, deletion, substitution, or adjacent transposition.
(define (compiler-load-manifest-near-key? [left : (& str)] [right : (& str)]) : bool
  (let
    [n : i64 (string.string-length left)]
    [m : i64 (string.string-length right)]
    (when (> n m) (return (compiler-load-manifest-near-key? right left)))
    (when (> (- m n) 1) (return false))
    (let
      [first : i64 0]
      (while (and
        (< first n)
        (= (string.string-ref left first) (string.string-ref right first)))
        (+= first 1))
      (cond
        [(= first n) (= (- m n) 1)]
        [(= m (+ n 1))
          (string.is-string-prefix-at
            right
            (& (string.substring left first (- n first)))
            (+ first 1))]
        [(string.is-string-prefix-at
            right
            (& (string.substring left (+ first 1) (- n (+ first 1))))
            (+ first 1))
          true]
        [else
          (and
            (< (+ first 1) n)
            (=
              (string.string-ref left first)
              (string.string-ref right (+ first 1)))
            (=
              (string.string-ref left (+ first 1))
              (string.string-ref right first))
            (string.is-string-prefix-at
              right
              (& (string.substring left (+ first 2) (- n (+ first 2))))
              (+ first 2)))]))))

(define (compiler-load-manifest-key-help [key : (& str)] [allowed : (& str)]) : String
  (let
    [index : i64 0]
    [count : i64 (string.string-length allowed)]
    (while (< index count)
      (let
        [space : i64 (string.index-of-byte allowed index (cast ' ' : u8))]
        [end : i64
          (if (< space 0)
            count
            space)]
        [candidate : String (string.substring allowed index (- end index))]
        (when
          (compiler-load-manifest-near-key? key (& candidate))
          (return (str_cat.str-cat "did you mean `" candidate "`?")))
        (set! index (+ end 1))))
    (str_cat.str-cat "expected one of: " (string.copy allowed))))

(define (compiler-load-manifest-unknown-field
  [path : (& str)]
  [field : reader.SpannedSexpr]
  [key : String]
  [allowed : String]) : (Box cdiag.CompilerDiagnostic)
  (let
    [help : String (compiler-load-manifest-key-help (& key) (& allowed))]
    (compiler-load-manifest-setting-expected
      path
      field
      (str_cat.str-cat "unknown manifest field `" key "`")
      help)))

(define (compiler-load-manifest-target-value
  [value : reader.SpannedSexpr]
  [path : (& str)]) : ResultCompilerPkgTarget
  (match (reader.spanned-sexpr-view value)
    [(Sym id _)
      (let
        [name : String (compiler-load-symbol-text id)]
        (cond
          [(string.eq name "linux-x86_64") (Ok Linux)]
          [(string.eq name "windows-x86_64") (Ok Windows)]
          [else
            (Err
              (compiler-load-manifest-setting-expected
                path
                value
                (str_cat.str-cat
                  "unknown manifest target `"
                  (string.copy (& name))
                  "`")
                (compiler-load-manifest-key-help
                  (& name)
                  "linux-x86_64 windows-x86_64")))]))]
    [_
      (Err
        (compiler-load-manifest-setting-error
          path
          value
          "manifest target must be a symbol"))]))

(define (compiler-load-manifest-setting-list
  [path : (& str)]
  [field : reader.SpannedSexpr]
  [values : (& program (Slice reader.SpannedSexpr))]
  [key : (& str)]) : ResultCompilerPkgStringList
  (let
    [is-cfg : bool (string.eq key "cfg")]
    [out : svec.Vec (svec.new)]
    (when
      (= (length values) 0)
      (return
        (Err
          (compiler-load-manifest-setting-error
            path
            field
            (str_cat.str-cat
              "manifest field `"
              (string.copy key)
              "` requires a value")))))
    (for [index (iterator.range 0 (length values))]
      (let
        [value : reader.SpannedSexpr (array-ref values index)]
        (match (reader.spanned-sexpr-view value)
          [(Str id _)
            (let
              [text : String (compiler-load-manifest-owned-intern-text id)]
              (when
                (string.eq text "")
                (return
                  (Err
                    (compiler-load-manifest-setting-error
                      path
                      value
                      (str_cat.str-cat
                        "manifest field `"
                        (string.copy key)
                        "` values must not be empty")))))
              (when
                (and
                  is-cfg
                  (or
                    (string.eq text "compiler-backtrace")
                    (target_cfg.compiler-target-derived-cfg? (& text))))
                (return
                  (Err
                    (compiler-load-manifest-setting-expected
                      path
                      value
                      (str_cat.str-cat
                        "manifest cfg `"
                        text
                        "` conflicts with target selection")
                      "select a target with the target field or --target"))))
              (svec.push-ref! (&mut out) text))]
          [_
            (return
              (Err
                (compiler-load-manifest-setting-error
                  path
                  value
                  (str_cat.str-cat
                    "manifest field `"
                    (string.copy key)
                    "` values must be strings"))))])))
    (Ok out)))

(define (compiler-load-manifest-project-option!
  [path : (& str)]
  [field : reader.SpannedSexpr]
  [values : (& program (Slice reader.SpannedSexpr))]
  [key : (& str)]
  [out : (&mut CompilerPkgOverrides)]) : ResultCompilerPkgField
  (let
    [is-cfg : bool (string.eq key "cfg")]
    (when
      (>
        (if is-cfg
          (svec.len (& out.cfgs))
          (svec.len (& out.stdlib-roots)))
        0)
      (return
        (Err
          (compiler-load-manifest-setting-duplicate
            path
            field
            (string.copy key)))))
    (let
      [items (try (compiler-load-manifest-setting-list path field values key))]
      (if is-cfg
        (set! out.cfgs items)
        (set! out.stdlib-roots items)))
    (Ok)))

(define (compiler-load-manifest-opt-level [value : reader.SpannedSexpr]) : i64
  (match (reader.spanned-sexpr-view value)
    [(Int level _ _)
      (if (and (>= level 0) (<= level 2))
        level
        -1)]
    [(Sym id _)
      (if (string.eq (compiler-load-symbol-text id) "s")
        3
        -1)]
    [_ -1]))

(define (compiler-load-manifest-profile-option!
  [path : (& str)]
  [field : reader.SpannedSexpr]
  [values : (& program (Slice reader.SpannedSexpr))]
  [key : (& str)]
  [out : (&mut CompilerPkgOverrides)]) : ResultCompilerPkgField
  (let
    [present : bool
      (cond
        [(string.eq key "opt-level") (>= out.opt-level 0)]
        [(string.eq key "debug") out.has-debug]
        [else out.has-backend-mode])]
    (when
      present
      (return
        (Err
          (compiler-load-manifest-setting-duplicate
            path
            field
            (string.copy key)))))
    (match values
      [(slice value)
        (cond
          [(string.eq key "opt-level")
            (let
              [level : i64 (compiler-load-manifest-opt-level value)]
              (when
                (< level 0)
                (return
                  (Err
                    (compiler-load-manifest-setting-error
                      path
                      value
                      "manifest opt-level must be 0, 1, 2, or s"))))
              (set! out.opt-level level))]
          [(string.eq key "debug")
            (match (reader.spanned-sexpr-view value)
              [(Sym id _)
                (let
                  [name : String (compiler-load-symbol-text id)]
                  (unless
                    (or (string.eq name "true") (string.eq name "false"))
                    (return
                      (Err
                        (compiler-load-manifest-setting-error
                          path
                          value
                          "manifest debug must be true or false"))))
                  (set! out.debug (string.eq name "true"))
                  (set! out.has-debug true))]
              [_
                (return
                  (Err
                    (compiler-load-manifest-setting-error
                      path
                      value
                      "manifest debug must be true or false")))])]
          [else
            (let
              [mode : String
                (match (reader.spanned-sexpr-view value)
                  [(Sym id _) (compiler-load-symbol-text id)]
                  [_ ""])]
              (match (cli_option.cli-option-backend-mode mode)
                [(Ok backend)
                  (set! out.backend-mode backend)
                  (set! out.has-backend-mode true)]
                [(Err _)
                  (return
                    (Err
                      (compiler-load-manifest-setting-error
                        path
                        value
                        "manifest backend-mode must be scalar, sse2, avx2, or avx512")))]))])
        (Ok)]
      [_
        (Err
          (compiler-load-manifest-setting-error
            path
            field
            (str_cat.str-cat
              "manifest field `"
              (string.copy key)
              "` takes a single value")))])))

(define (compiler-load-manifest-lint!
  [path : (& str)]
  [fields : (& (Slice reader.SpannedSexpr))]
  [out : (&mut CompilerPkgOverrides)]) : ResultCompilerPkgField
  (for [i (iterator.range 0 (length fields))]
    (let
      [field : reader.SpannedSexpr (array-ref fields i)]
      [decl : lint_schema.LintDeclaration
        (match (reader.spanned-sexpr-view field)
          [(List (slice (Sym key _) (Sym subject _) value) _)
            (let
              [kind : String (compiler-load-symbol-text key)]
              [name : String (compiler-load-symbol-text subject)]
              (cond
                [(string.eq kind "baseline")
                  (let
                    [mode : lint_schema.BaselineMode
                      (cond
                        [(string.eq name "check") Check]
                        [(string.eq name "ratchet") Ratchet]
                        [(string.eq name "generate") Generate]
                        [else
                          (return
                            (Err
                              (compiler-load-manifest-setting-error
                                path
                                field
                                "expected baseline check, ratchet or generate with a path")))])]
                    (match (reader.spanned-sexpr-view value)
                      [(Str id _)
                        (let
                          [logical : String
                            (compiler-load-manifest-owned-intern-text id)]
                          (when
                            (string.eq logical "")
                            (return
                              (Err
                                (compiler-load-manifest-setting-error
                                  path
                                  value
                                  "empty lint baseline path"))))
                          (Baseline mode logical))]
                      [_
                        (return
                          (Err
                            (compiler-load-manifest-setting-error
                              path
                              value
                              "lint baseline path must be a string")))]))]
                [(or (string.eq kind "rule") (string.eq kind "group"))
                  (let
                    [text : String
                      (match (reader.spanned-sexpr-view value)
                        [(Sym id _) (compiler-load-symbol-text id)]
                        [_ ""])]
                    [level : lint_core.LintLevel
                      (cond
                        [(string.eq text "allow") Allow]
                        [(string.eq text "warn") Warn]
                        [(string.eq text "deny") Deny]
                        [(string.eq text "forbid") Forbid]
                        [else
                          (return
                            (Err
                              (compiler-load-manifest-setting-error
                                path
                                value
                                "lint level must be allow, warn, deny or forbid")))])]
                    (if (string.eq kind "rule")
                      (Rule name level)
                      (Group name level)))]
                [else
                  (return
                    (Err
                      (compiler-load-manifest-setting-error
                        path
                        field
                        "unknown lint declaration")))]))]
          [(List (slice (Sym key _) (Sym mode _)) _)
            (if (and
              (string.eq (compiler-load-symbol-text key) "baseline")
              (string.eq (compiler-load-symbol-text mode) "disabled"))
              (Baseline Disabled "")
              (return
                (Err
                  (compiler-load-manifest-setting-error
                    path
                    field
                    "lint declaration requires a value"))))]
          [_
            (return
              (Err
                (compiler-load-manifest-setting-error
                  path
                  field
                  "invalid lint declaration")))])]
      (lint_decls.push-ref!
        (&mut out.lint)
        (lint_schema.SpannedLintDeclaration
          decl
          (string.copy path)
          (reader.spanned-sexpr-span field)))))
  (Ok))

(define (compiler-load-manifest-scoped-overrides
  [path : (& str)]
  [fields : (& program (Slice reader.SpannedSexpr))]
  [profile : bool]) : ResultCompilerPkgOverrides
  (let
    [out : CompilerPkgOverrides (compiler-pkg-overrides-empty)]
    (for [index (iterator.range 0 (length fields))]
      (let
        [field : reader.SpannedSexpr (array-ref fields index)]
        (match (reader.spanned-sexpr-view field)
          [(List (slice (Sym id _) & values) _)
            (let
              [key : String (compiler-load-symbol-text id)]
              (cond
                [(string.eq key "lint")
                  (try (compiler-load-manifest-lint! path values (&mut out)))]
                [(and
                    profile
                    (or
                      (string.eq key "opt-level")
                      (string.eq key "debug")
                      (string.eq key "backend-mode")))
                  (try
                    (compiler-load-manifest-profile-option!
                      path
                      field
                      values
                      (& key)
                      (&mut out)))]
                [(and
                    (not profile)
                    (or (string.eq key "cfg") (string.eq key "stdlib-root")))
                  (try
                    (compiler-load-manifest-project-option!
                      path
                      field
                      values
                      (& key)
                      (&mut out)))]
                [else
                  (return
                    (Err
                      (compiler-load-manifest-unknown-field
                        path
                        field
                        key
                        (if profile
                          "opt-level debug backend-mode lint"
                          "cfg stdlib-root lint"))))]))]
          [_
            (return
              (Err
                (compiler-load-manifest-setting-error
                  path
                  field
                  "manifest section fields must be named lists")))])))
    (Ok out)))

(defenum ResultCompilerPkgSettings
  (:must-use)
  (Ok CompilerPkgSettings)
  (Err (Box cdiag.CompilerDiagnostic)))

(define (compiler-load-manifest-section
  [path : (& str)]
  [field : reader.SpannedSexpr]
  [values : (& program (Slice reader.SpannedSexpr))]
  [profile : bool]
  [seen : (&mut (Array bool 4))]
  [settings : CompilerPkgSettings]) : ResultCompilerPkgSettings
  (match values
    [(slice selector & fields)
      (let
        [scope : i64
          (if profile
            (match (reader.spanned-sexpr-view selector)
              [(Sym id _)
                (let
                  [name : String (compiler-load-symbol-text id)]
                  (cond
                    [(string.eq name "dev") 0]
                    [(string.eq name "release") 1]
                    [else -1]))]
              [_ -1])
            (match (try (compiler-load-manifest-target-value selector path))
              [(Linux) 2]
              [(Windows) 3]))]
        (when
          (< scope 0)
          (return
            (Err
              (compiler-load-manifest-setting-expected
                path
                selector
                "invalid manifest profile"
                "use dev or release"))))
        (when
          (array-ref seen scope)
          (return
            (Err
              (compiler-load-manifest-setting-error
                path
                field
                (if profile
                  "duplicate manifest profile section"
                  "duplicate manifest target-settings section")))))
        (let
          [overrides
            (try (compiler-load-manifest-scoped-overrides path fields profile))]
          [out : CompilerPkgSettings settings]
          (set! (array-ref seen scope) true)
          (cond
            [(= scope 0) (set! out.dev overrides)]
            [(= scope 1) (set! out.release overrides)]
            [(= scope 2) (set! out.linux overrides)]
            [else (set! out.windows overrides)])
          (Ok out)))]
    [_
      (Err
        (compiler-load-manifest-setting-error
          path
          field
          "manifest section requires a selector"))]))

(define (compiler-load-manifest-with-kind
  [manifest : CompilerPkgManifest]
  [kind : CompilerPkgKind]) : CompilerPkgManifest
  (let
    [out : CompilerPkgManifest manifest]
    (set! out.kind kind)
    (set! out.entry (compiler-load-manifest-default-entry kind))
    out))

(define (compiler-load-manifest-basic-field
  [path : (& str)]
  [field : reader.SpannedSexpr]
  [values : (& program (Slice reader.SpannedSexpr))]
  [key : (& str)]
  [manifest : CompilerPkgManifest]) : ResultCompilerPkgManifestDiagnostic
  (let
    [out : CompilerPkgManifest manifest]
    (cond
      [(string.eq key "dependencies")
        (set! out.deps (try (compiler-load-manifest-parse-deps path values)))]
      [(string.eq key "link")
        (set! out.link (try (compiler-load-manifest-parse-link path values)))]
      [(string.eq key "kind")
        (match (compiler-load-manifest-kind-value values)
          [(Ok kind) (set! out.kind kind)]
          [(Err message)
            (return
              (Err (compiler-load-manifest-setting-error path field message)))])]
      [else
        (let
          [value : String
            (match (compiler-load-manifest-string-value
              values
              (string.copy key))
              [(Ok text) text]
              [(Err message)
                (return
                  (Err
                    (compiler-load-manifest-setting-error path field message)))])]
          (when
            (string.eq value "")
            (return
              (Err
                (compiler-load-manifest-setting-error
                  path
                  field
                  (str_cat.str-cat
                    "manifest field `"
                    (string.copy key)
                    "` must not be empty")))))
          (cond
            [(string.eq key "name")
              (unless
                (compiler-load-package-token-valid? (& value))
                (return
                  (Err
                    (compiler-load-manifest-setting-error
                      path
                      field
                      "manifest field `name` may only contain ASCII letters, digits, '-' and '_'"))))
              (set! out.name value)]
            [(string.eq key "version") (set! out.version value)]
            [else
              (unless
                (compiler-load-normal-relative-entry? (& value))
                (return
                  (Err
                    (compiler-load-manifest-setting-error
                      path
                      field
                      "manifest field `entry` must be a normal relative path below the manifest directory"))))
              (set! out.entry value)]))])
    (Ok out)))

(define (compiler-load-manifest-fields
  [path : (& str)]
  [form : reader.SpannedSexpr]
  [fields : (& program (Slice reader.SpannedSexpr))]) : ResultCompilerPkgManifestDiagnostic
  (let
    [out : CompilerPkgManifest
      (CompilerPkgManifest
        ""
        ""
        (CompilerPkgKindBin)
        ""
        (compiler-pkg-deps-empty)
        (compiler-pkg-link-empty)
        (compiler-pkg-settings-empty)
        ""
        ""
        ""
        (compiler-pkg-unread-lock))]
    [seen : (Array bool 6) (make-array bool 6)]
    [scopes : (Array bool 4) (make-array bool 4)]
    (for [index (iterator.range 0 (length fields))]
      (let
        [field : reader.SpannedSexpr (array-ref fields index)]
        (match (reader.spanned-sexpr-view field)
          [(List (slice (Sym id _) & values) _)
            (let
              [key : String (compiler-load-symbol-text id)]
              (cond
                [(or
                    (string.eq key "profile")
                    (string.eq key "target-settings"))
                  (set!
                    out.settings
                    (try
                      (compiler-load-manifest-section
                        path
                        field
                        values
                        (string.eq key "profile")
                        (&mut scopes)
                        out.settings)))]
                [(string.eq key "lint")
                  (try
                    (compiler-load-manifest-lint!
                      path
                      values
                      (&mut out.settings.project)))]
                [(string.eq key "target")
                  (when
                    out.settings.has-target
                    (return
                      (Err
                        (compiler-load-manifest-setting-duplicate
                          path
                          field
                          key))))
                  (match values
                    [(slice value)
                      (set!
                        out.settings.target
                        (try (compiler-load-manifest-target-value value path)))
                      (set! out.settings.has-target true)]
                    [_
                      (return
                        (Err
                          (compiler-load-manifest-setting-error
                            path
                            field
                            "manifest field `target` takes a single value")))])]
                [(or (string.eq key "cfg") (string.eq key "stdlib-root"))
                  (try
                    (compiler-load-manifest-project-option!
                      path
                      field
                      values
                      (& key)
                      (&mut out.settings.project)))]
                [else
                  (let
                    [slot : i64
                      (cond
                        [(string.eq key "name") 0]
                        [(string.eq key "version") 1]
                        [(string.eq key "kind") 2]
                        [(string.eq key "entry") 3]
                        [(string.eq key "dependencies") 4]
                        [(string.eq key "link") 5]
                        [else -1])]
                    (when
                      (< slot 0)
                      (return
                        (Err
                          (compiler-load-manifest-unknown-field
                            path
                            field
                            key
                            "name version kind entry dependencies link target cfg stdlib-root profile target-settings lint"))))
                    (when
                      (array-ref seen slot)
                      (return
                        (Err
                          (compiler-load-manifest-setting-duplicate
                            path
                            field
                            key))))
                    (set!
                      out
                      (try
                        (compiler-load-manifest-basic-field
                          path
                          field
                          values
                          (& key)
                          out)))
                    (set! (array-ref seen slot) true))]))]
          [(List (slice _ & _) _)
            (return
              (Err
                (compiler-load-manifest-setting-error
                  path
                  field
                  "package fields must start with a field name")))]
          [_
            (return
              (Err
                (compiler-load-manifest-setting-error
                  path
                  field
                  "package fields must be lists like `(name \"...\")`")))])))
    (cond
      [(not (array-ref seen 0))
        (Err
          (compiler-load-manifest-setting-error
            path
            form
            "manifest missing required field `name`"))]
      [(not (array-ref seen 1))
        (Err
          (compiler-load-manifest-setting-error
            path
            form
            "manifest missing required field `version`"))]
      [else
        (unless
          (array-ref seen 3)
          (set! out.entry (compiler-load-manifest-default-entry out.kind)))
        (Ok out)])))

(define (compiler-load-manifest-form-error
  [path : String]
  [form : reader.SpannedSexpr]
  [message : String])
  (:cold) : (Box cdiag.CompilerDiagnostic)
  (box
    (compiler-load-manifest-diagnostic-from-span
      ManifestSyntax
      path
      (reader.spanned-sexpr-span form)
      message)))

(define (compiler-load-manifest-from-form
  [path : (& str)]
  [form : reader.SpannedSexpr]) : ResultCompilerPkgManifestDiagnostic
  (match (reader.spanned-sexpr-view form)
    [(List (slice (Sym id _) & fields) _)
      (let
        [name : String (compiler-load-symbol-text id)]
        (if (string.eq name "package")
          (compiler-load-manifest-fields path form fields)
          (Err
            (compiler-load-manifest-form-error
              (string.copy path)
              form
              (str_cat.str-cat "expected `package` form, got `" name "`")))))]
    [(List (slice _ & _) _)
      (Err
        (compiler-load-manifest-form-error
          (string.copy path)
          form
          "manifest must start with `package`"))]
    [_
      (Err
        (compiler-load-manifest-form-error
          (string.copy path)
          form
          "manifest must be a `(package ...)` form"))]))

(defenum CompilerLoadMaybeManifestField
  (NoField)
  (Field reader.SpannedSexpr))

(define (compiler-load-manifest-find-field-in
  [fields : (& program (Slice reader.SpannedSexpr))]
  [target : (& str)]) : CompilerLoadMaybeManifestField
  (for [index (iterator.range 0 (length fields))]
    (let
      [field : reader.SpannedSexpr (array-ref fields index)]
      (match (reader.spanned-sexpr-view field)
        [(List (slice (Sym name _) & _) _)
          (when
            (string.eq (compiler-load-symbol-text name) target)
            (return (Field field)))]
        [_ unit])))
  (NoField))

(define (compiler-load-manifest-find-field
  [form : reader.SpannedSexpr]
  [target : (& str)]) : CompilerLoadMaybeManifestField
  (match (reader.spanned-sexpr-view form)
    [(List (slice (Sym name _) & fields) _)
      (if (string.eq (compiler-load-symbol-text name) "package")
        (compiler-load-manifest-find-field-in fields target)
        (NoField))]
    [_ (NoField)]))

(define (compiler-load-manifest-form-has-field?
  [form : reader.SpannedSexpr]
  [target : (& target str)]) : bool
  (match (compiler-load-manifest-find-field form target)
    [(Field _) true]
    [(NoField) false]))

(define (compiler-load-manifest-needs-kind-inference?
  [form : reader.SpannedSexpr]) : bool
  (and
    (not (compiler-load-manifest-form-has-field? form "kind"))
    (not (compiler-load-manifest-form-has-field? form "entry"))))

(define (compiler-load-manifest-convention-path
  [manifest-path : (& manifest-path str)]
  [relative : String]) : String
  (compiler-load-join-root-path (compiler-load-dirname manifest-path) relative))

(define (compiler-load-manifest-infer-kind-from-files [manifest-path : (& str)]) : ResultCompilerPkgKind
  (let
    [has-main : bool
      (io.file-exists?
        (compiler-load-manifest-convention-path manifest-path "src/main.tl"))]
    [has-lib : bool
      (io.file-exists?
        (compiler-load-manifest-convention-path manifest-path "src/lib.tl"))]
    (cond
      [(and has-main (not has-lib)) (Ok (CompilerPkgKindBin))]
      [(and has-lib (not has-main)) (Ok (CompilerPkgKindLib))]
      [(and has-main has-lib)
        (Err
          "manifest omits `kind` and `entry`, but both `src/main.tl` and `src/lib.tl` exist; add explicit `kind` or `entry`")]
      [else
        (Err
          "manifest omits `kind` and `entry`, but neither `src/main.tl` nor `src/lib.tl` exists; add `kind` and `entry` or create a conventional entry file")])))

;: Preserve the legacy `manifest: ...` syntax-error message while attaching the
;: reader span to the source-facing diagnostic result.
(define (compiler-load-manifest-source-error-diagnostic
  [path : String]
  [err : (& token.SourceError)])
  (:cold) : cdiag.CompilerDiagnostic
  (compiler-load-manifest-diagnostic-from-span
    ManifestSyntax
    path
    (token.SourceSpan
      err.span.start-line
      err.span.start-col
      err.span.end-line
      err.span.end-col)
    (str_cat.str-cat "manifest: " (string.copy (& err.message)))))

(define (compiler-load-manifest-validation-diagnostic
  [path : String]
  [form : reader.SpannedSexpr]
  [message : String])
  (:cold) : cdiag.CompilerDiagnostic
  (compiler-load-manifest-diagnostic-from-span
    ManifestValidation
    path
    (reader.spanned-sexpr-span form)
    message))

(define (compiler-load-manifest-kind-span [form : reader.SpannedSexpr]) : token.SourceSpan
  (match (compiler-load-manifest-find-field form "kind")
    [(Field field) (reader.spanned-sexpr-span field)]
    ;; An inferred kind applies to the package as a whole.
    [(NoField) (reader.spanned-sexpr-span form)]))

(define (compiler-load-manifest-rev-error
  [path : String]
  [alias : ci.InternSyntaxId]
  [span : token.SourceSpan])
  (:cold) : ResultCompilerPkgManifestDiagnostic
  (Err
    (box
      (compiler-load-manifest-diagnostic-from-span
        DependencyPolicy
        path
        span
        (str_cat.str-cat
          "manifest dependency `"
          (compiler-load-symbol-text alias)
          "` rev must be a full lowercase hexadecimal object ID (40 or 64 digits); use tag/branch or the full object ID")))))

;; This runs only after structural parsing and the library-dependency rule.
;; Keep the pin's source span instead of reporting the whole manifest.
(define (compiler-load-manifest-validate-rev-entries
  [path : String]
  [entries : (& program (Slice reader.SpannedSexpr))]
  [manifest : CompilerPkgManifest]) : ResultCompilerPkgManifestDiagnostic
  (match entries
    [(slice entry & rest)
      (match (reader.spanned-sexpr-view entry)
        [(List (slice (Sym alias _) source) _)
          (match (reader.spanned-sexpr-view source)
            [(Str value span)
              (let
                [text : String (ci.intern-id-str value)]
                (when
                  (compiler-load-github-dependency-path? (& text))
                  (let
                    [hash : i64
                      (string.index-of-byte (& text) 0 (cast '#' : u8))]
                    (when
                      (and
                        (>= hash 0)
                        (compiler-load-string-prefix-at? (& text) "#rev=" hash)
                        (not
                          (package_cache_core.package-cache-canonical-commit?
                            (&
                              (string.substring
                                (& text)
                                (+ hash 5)
                                (- (string.string-length (& text)) (+ hash 5)))))))
                      (return
                        (compiler-load-manifest-rev-error path alias span))))))]
            [(List (slice (Sym head _) (Str _ _) pin) _)
              (when
                (string.eq (compiler-load-symbol-text head) "github")
                (match (reader.spanned-sexpr-view pin)
                  [(List (slice (Sym kind _) (Str value _)) span)
                    (when
                      (and
                        (string.eq (compiler-load-symbol-text kind) "rev")
                        (not
                          (package_cache_core.package-cache-canonical-commit?
                            (& (ci.intern-id-str value)))))
                      (return
                        (compiler-load-manifest-rev-error path alias span)))]
                  [_ unit]))]
            [_ unit])]
        [_ unit])
      (compiler-load-manifest-validate-rev-entries path rest manifest)]
    [_ (Ok manifest)]))

(define (compiler-load-manifest-validate-rev-fields
  [path : String]
  [fields : reader.SpannedSexpr]
  [manifest : CompilerPkgManifest]) : ResultCompilerPkgManifestDiagnostic
  (match (reader.spanned-sexpr-view fields)
    [(List (slice field & _) _)
      (match (reader.spanned-sexpr-view field)
        [(List (slice (Sym name _) & entries) _)
          (when
            (string.eq (compiler-load-symbol-text name) "dependencies")
            (return
              (compiler-load-manifest-validate-rev-entries
                path
                entries
                manifest)))]
        [_ unit])
      (compiler-load-manifest-validate-rev-fields
        path
        (reader.spanned-sexpr-drop fields 1)
        manifest)]
    [_ (Ok manifest)]))

;: Enforce dependency-free library artifacts after kind inference and attach
;: the diagnostic to the field that selects the library kind.
(define (compiler-load-manifest-validate-library-dependencies
  [path : String]
  [form : reader.SpannedSexpr]
  [manifest : CompilerPkgManifest]) : ResultCompilerPkgManifestDiagnostic
  (match (compiler-pkg-manifest-first-library-dependency (& manifest))
    [(NoDependency)
      (compiler-load-manifest-validate-rev-fields
        path
        (reader.spanned-sexpr-drop form 1)
        manifest)]
    [(Dependency dep)
      (Err
        (box
          (compiler-load-manifest-diagnostic-from-span
            DependencyPolicy
            path
            (compiler-load-manifest-kind-span form)
            (compiler-pkg-library-dependency-message manifest.name dep.alias))))]))

(define (compiler-load-parse-manifest-form
  [path : String]
  [form : reader.SpannedSexpr]
  [infer-kind : bool]) : ResultCompilerPkgManifestDiagnostic
  (let
    [manifest (try (compiler-load-manifest-from-form (& path) form))]
    (if (and infer-kind (compiler-load-manifest-needs-kind-inference? form))
      (match (compiler-load-manifest-infer-kind-from-files (& path))
        [(Ok kind)
          (compiler-load-manifest-validate-library-dependencies
            path
            form
            (compiler-load-manifest-with-kind manifest kind))]
        [(Err message)
          (Err
            (box
              (compiler-load-manifest-validation-diagnostic path form message)))])
      (compiler-load-manifest-validate-library-dependencies path form manifest))))

(define (compiler-load-parse-manifest-source
  [path : String]
  [source : (& str)]
  [infer-kind : bool]) : ResultCompilerPkgManifestDiagnostic
  (let
    [mark : i64 (reader.sp-node-pool-len)]
    [result : ResultCompilerPkgManifestDiagnostic
      (match (lexer.spanned-result source)
        [(Err err)
          (Err
            (box
              (compiler-load-manifest-source-error-diagnostic
                (string.copy (& path))
                (& err))))]
        [(Ok toks)
          (match (reader.spanned-result (& toks))
            [(Err err)
              (Err
                (box
                  (compiler-load-manifest-source-error-diagnostic
                    (string.copy (& path))
                    (& err))))]
            [(Ok form)
              (compiler-load-parse-manifest-form
                (string.copy (& path))
                form
                infer-kind)])])]
    (reader.sp-node-pool-truncate! mark)
    (match result
      [(Ok manifest)
        (match (manifest_sha256.digest (byte_buf.str-as-bytes source))
          [(Sha256FinalizeOk digest)
            (set! manifest.source-digest (manifest_sha256.to-hex (& digest)))
            (set! manifest.source-text (string.copy source))
            (Ok manifest)]
          [(Sha256FinalizeErr _)
            (Err
              (box
                (cdiag.compiler-diagnostic-package-at-start
                  ManifestRead
                  path
                  "cannot hash package manifest")))])]
      [(Err diag) (Err diag)])))

(define (compiler-load-parse-manifest-diagnostic
  [path : String]
  [source : (& str)]) : ResultCompilerPkgManifestDiagnostic
  (compiler-load-parse-manifest-source path source false))

(define (compiler-load-validate-package-edit [path : String] [text : String])
  (:cold) : package_edit.ResultPackageLockString
  (match (compiler-load-parse-manifest-diagnostic-infer-kind path (& text))
    [(Ok _) (Ok "")]
    [(Err diag)
      (Err (cdiag.compiler-diagnostic-render-source (deref diag) text))]))

(define (compiler-load-parse-manifest-diagnostic-infer-kind
  [path : String]
  [source : (& str)]) : ResultCompilerPkgManifestDiagnostic
  (compiler-load-parse-manifest-source path source true))

(define (compiler-load-manifest-input-matches?
  [input : (& CompilerPackageManifestInput)]
  [path : (& str)]) : bool
  (string.eq (& input.path) path))

(define (compiler-load-manifest-input-present?
  [input : (& CompilerPackageManifestInput)]) : bool
  (match (& input.value)
    [(Admitted _) true]
    [(Rejected _ _ _ present) present]))

(define (compiler-load-manifest-input-index [path : (& str)]) : i64
  (let
    [count : i64 (array-length compiler-load-active-session-state.manifests)]
    (when
      (> count 0)
      (let
        [canonical : String (compiler-load-canonical-path path)]
        (for [index (iterator.range 0 count)]
          (when
            (compiler-load-manifest-input-matches?
              (& (array-ref compiler-load-active-session-state.manifests index))
              (& canonical))
            (return index)))))
    -1))

;; Directory markers on the admitted entry's ancestor chain determine package
;; ownership. Bind their presence during acquisition, including the absence of
;; a closer marker. Unrelated source directories retain normal discovery.
(define (compiler-load-normalized-dirname [path : (& str)]) : String
  (fs.path-normalize (& (compiler-load-dirname path))))

(define (compiler-load-manifest-entry-directory
  [root : (& str)]
  [entry : (& str)]) : String
  (compiler-load-normalized-dirname (& (fs.path-join root entry))))

(define (compiler-load-acquire-entry-boundary
  [path : (& str)]
  [entry : (& str)]) : String
  (if (not (fs.path-safe-relative? entry))
    ""
    (let
      [root : String
        (compiler-load-normalized-dirname
          (& (compiler-load-canonical-path path)))]
      [dir : String (compiler-load-manifest-entry-directory (& root) entry)]
      (while (and
        (not (string.eq (& dir) (& root)))
        (compiler-load-path-under-root? (& dir) (& root)))
        (when
          (io.file-exists? (fs.path-join (& dir) "typelisp.pkg"))
          (return dir))
        (set! dir (compiler-load-normalized-dirname (& dir))))
      root)))

(define (compiler-load-entry-boundary-presence
  [input : (& CompilerPackageManifestInput)]
  [dir : (& str)]) : i64
  (match (& input.value)
    [(Rejected _ _ _ _) -1]
    [(Admitted manifest)
      (cond
        [(string.eq (& manifest.entry-boundary) "") -1]
        [(string.eq dir (& manifest.entry-boundary)) 1]
        [(compiler-load-path-under-root? dir (& manifest.entry-boundary))
          (let
            [entry-dir : String
              (compiler-load-manifest-entry-directory
                (& (compiler-load-normalized-dirname (& input.path)))
                (& manifest.entry))]
            (if (or
              (string.eq (& entry-dir) dir)
              (compiler-load-path-under-root? (& entry-dir) dir))
              0
              -1))]
        [else -1])]))

(define (compiler-load-manifest-present? [path : (& str)]) : bool
  (when
    (match (compiler-load-fetched-source
      (& compiler-load-active-session-state.invocation-paths)
      path)
      [(Untracked) true]
      [_ false])
    (return false))
  (let
    [count : i64 (array-length compiler-load-active-session-state.manifests)]
    (when
      (> count 0)
      (let
        [frozen : i64 (compiler-load-manifest-input-index path)]
        (when
          (>= frozen 0)
          (return
            (compiler-load-manifest-input-present?
              (&
                (array-ref compiler-load-active-session-state.manifests frozen)))))
        (let
          [dir : String
            (compiler-load-normalized-dirname
              (& (compiler-load-canonical-path path)))]
          (for [i (iterator.range 0 count)]
            (let
              [present : i64
                (compiler-load-entry-boundary-presence
                  (& (array-ref compiler-load-active-session-state.manifests i))
                  (& dir))]
              (when (>= present 0) (return (= present 1))))))))
    (not (compiler-load-source-absent? path))))

(define (compiler-load-manifest-source
  [path : (& str)]
  [coordinate : bool]
  [lock-input : (&mut package_edit.ResultPackageLockSnapshot)]) : io.ResultIoString
  (let
    [provider : CompilerLoadSourceProvider
      (compiler-load-session-state-source-provider
        (& compiler-load-active-session-state))]
    [overlay : bool
      (and
        provider.active
        (>=
          (source_overlay.compiler-source-overlay-find
            (& provider.overlay)
            (& (compiler-load-source-provider-canonical-path (& provider) path)))
          0))]
    [read-text : (-> (& str) io.ResultIoString)
      (if overlay
        compiler-load-session-try-read-source-text
        compiler-load-try-read-file-text)]
    [result : io.ResultIoString
      (if (and
        coordinate
        (match (compiler-load-fetched-source
          (& compiler-load-active-session-state.invocation-paths)
          path)
          [(OutsideCheckout) true]
          [_ false]))
        (package_edit.package-edit-manifest-text path read-text lock-input)
        (read-text path))]
    ;; The optimistic read can be discarded. Record only the admitted disk bytes.
    (if overlay
      result
      (compiler-load-note-input-text path result))))

(define (compiler-load-parse-acquired-manifest
  [path : (& str)]
  [source : (& str)]) : ResultCompilerPkgManifestDiagnostic
  (let
    [manifest
      (try
        (compiler-load-parse-manifest-diagnostic-infer-kind
          (string.copy path)
          source))]
    (set!
      manifest.entry-boundary
      (compiler-load-acquire-entry-boundary path (& manifest.entry)))
    (Ok manifest)))

(define (compiler-load-capture-manifest-input
  [path : (& str)]
  [alias : (& str)]) : CompilerPackageManifestInput
  (compiler-load-admit-manifest-input path alias true))

(define (compiler-load-admit-manifest-input
  [path : (& str)]
  [alias : (& str)]
  [coordinate : bool]) : CompilerPackageManifestInput
  (let
    [lock-input : package_edit.ResultPackageLockSnapshot
      (compiler-pkg-unread-lock)]
    [frozen : i64 (compiler-load-manifest-input-index path)]
    (when
      (>= frozen 0)
      (return
        (clone-compiler-package-manifest-input
          (& (array-ref compiler-load-active-session-state.manifests frozen)))))
    (CompilerPackageManifestInput
      (compiler-load-canonical-path path)
      (match (compiler-load-manifest-source path coordinate (&mut lock-input))
        [(OkIoString source)
          (match (compiler-load-parse-acquired-manifest path (& source))
            [(Ok manifest)
              (set! manifest.lock-input lock-input)
              (Admitted manifest)]
            [(Err diag)
              (let
                [rendered : String
                  (cdiag.compiler-diagnostic-render-source
                    (cdiag.clone-compiler-diagnostic (& (deref diag)))
                    source)]
                (Rejected (string.copy alias) diag rendered true))])]
        [(ErrIoString error)
          (let
            [diag : cdiag.CompilerDiagnostic
              (cdiag.compiler-diagnostic-package-at-start
                ManifestRead
                (string.copy path)
                (str_cat.str-cat
                  "cannot read package manifest '"
                  (string.copy path)
                  "': "
                  (io.error-message error)))]
            [rendered : String
              (cdiag.compiler-diagnostic-render-tool-source (& diag))]
            (Rejected
              (string.copy alias)
              (box diag)
              rendered
              (not (compiler-load-source-absent? path))))]))))

;; Reading a captured failure returns the diagnostic acquired for this request.
(define (compiler-load-read-manifest [path : (& str)]) : ResultCompilerPkgManifestDiagnostic
  (let
    [input : CompilerPackageManifestInput
      (compiler-load-capture-manifest-input path "")]
    (match input.value
      [(Admitted manifest) (Ok manifest)]
      [(Rejected _ diag _ _) (Err diag)])))

(define (compiler-load-render-captured-manifest-diagnostic
  [input : (& CompilerPackageManifestInput)]
  [diag : cdiag.CompilerDiagnostic]) : String
  (match (& input.value)
    [(Rejected _ _ rendered _) (string.copy rendered)]
    [(Admitted manifest)
      (cdiag.compiler-diagnostic-render-source
        diag
        (string.copy (& manifest.source-text)))]))

(define (compiler-load-render-manifest-diagnostic
  [diag : cdiag.CompilerDiagnostic]) : String
  (when
    (cdiag.compiler-diagnostic-source-read-failure? (& diag))
    (return (cdiag.compiler-diagnostic-render-tool-source (& diag))))
  (let
    [path : String (cdiag.compiler-diagnostic-path (& diag))]
    [frozen : i64 (compiler-load-manifest-input-index (& path))]
    (when
      (>= frozen 0)
      (return
        (compiler-load-render-captured-manifest-diagnostic
          (& (array-ref compiler-load-active-session-state.manifests frozen))
          diag)))
    (match (compiler-load-manifest-source
      (& path)
      false
      (&mut (compiler-pkg-unread-lock)))
      [(OkIoString source)
        (cdiag.compiler-diagnostic-render-source diag source)]
      [(ErrIoString _) (cdiag.compiler-diagnostic-render-tool-source (& diag))])))

;; Package errors can point to binary artifacts or a checkout directory.
;; Only manifest errors use the manifest snapshot for source snippets.
(define (compiler-load-render-package-diagnostic
  [diag : cdiag.CompilerDiagnostic])
  (:cold) : String
  (let
    [code : String (cdiag.compiler-diagnostic-code-or-empty (& diag))]
    (if (or
      (string.eq (& code) "E0401")
      (string.eq (& code) "E0402")
      (string.eq (& code) "E0403")
      (string.eq (& code) "E0404"))
      (compiler-load-render-manifest-diagnostic diag)
      (cdiag.compiler-diagnostic-render-tool-source (& diag)))))

(define (compiler-load-missing-package-manifest-diagnostic [message : String])
  (:cold) : cdiag.CompilerDiagnostic
  (cdiag.compiler-diagnostic-package-at-start ManifestRead "." message))

;: --- pkg:<alias>/... import resolution ---------------------------------------
;: Resolve a `pkg:<alias>/<rest>` import against a parsed manifest's dependency
;: list, relative to the manifest directory: `<manifest-dir>/<dep-path>/<rest>`,
;: normalized. Rejects a missing alias, an empty/`/`-less spec, and a `rest`
;: that escapes the dependency root via `..`, preserving those diagnostics when
;: the import resolver runs inside the selfhost driver.
;: True when an import path is a package import (`pkg:<alias>/...`).
(define (compiler-load-pkg-import? [path : (& path str)]) : bool
  (compiler-load-string-prefix-at? path "pkg:" 0))

;: Index of the first '/' in `s` at or after `i`, or -1 if none.
(define (compiler-load-slash-index-from [s : (& s str)] [n : i64]) : i64
  (for [i (iterator.range 0 n)]
    (when (= (string.string-ref s i) '/') (return i)))
  -1)

;: True when a path is not a safe relative suffix below its package root.
(define (compiler-load-path-escapes? [path : (& str)]) : bool
  (not (compiler-load-safe-relative? path)))

;: Look up a dependency's root path by import alias.
(define (compiler-load-pkg-dep-lookup
  [deps : (& CompilerPkgDeps)]
  [target-alias : String]) : CompilerLoadMaybePath
  (let
    [ordered : CompilerPkgDepList
      (compiler-pkg-deps-list
        (owned_view.compiler-owned-reference-shared-view deps))]
    (for [index (iterator.range 0 (compiler-pkg-dep-list-count ordered))]
      (let
        [dep : CompilerPkgDep (compiler-pkg-dep-list-at ordered index)]
        (when
          (string.eq dep.alias target-alias)
          (return (CompilerLoadSomePath dep.path)))))
    (CompilerLoadNoPath)))

;: Resolve `pkg:<alias>/<rest>` against `deps`, relative to `manifest-dir`.
(define (compiler-load-resolve-pkg-import
  [import-path : String]
  [manifest-dir : String]
  [deps : (& CompilerPkgDeps)]) : ResultPkgResolve
  (let
    [body : String
      (string.substring import-path 4 (- (string.string-length import-path) 4))]
    [slash : i64
      (compiler-load-slash-index-from body (string.string-length body))]
    (if (< slash 0)
      (Err
        (str_cat.str-cat
          "compiler-load: pkg import missing '/' after alias: "
          import-path))
      (let
        [alias : String (string.substring body 0 slash)]
        [rest : String
          (string.substring
            body
            (+ slash 1)
            (- (string.string-length body) (+ slash 1)))]
        (if (= (string.string-length alias) 0)
          (Err
            (str_cat.str-cat
              "compiler-load: pkg import has empty alias: "
              import-path))
          (match (compiler-load-pkg-dep-lookup deps (string.copy alias))
            [(CompilerLoadNoPath)
              (Err
                (str_cat.str-cat
                  "compiler-load: unknown package alias '"
                  alias
                  "': "
                  import-path))]
            [(CompilerLoadSomePath dep-path)
              (if (compiler-load-github-dependency-path?
                (& (string.copy dep-path)))
                (Err
                  (str_cat.str-cat
                    "compiler-load: GitHub dependency '"
                    alias
                    "' requires fetch support: "
                    import-path))
                (let
                  [norm-rest : String (compiler-load-normalize-path rest)]
                  (if (compiler-load-path-escapes? (& (string.copy norm-rest)))
                    (Err
                      (str_cat.str-cat
                        "compiler-load: pkg import escapes package root: "
                        import-path))
                    (Ok
                      (compiler-load-normalize-path
                        (compiler-load-join-root-path
                          (compiler-load-dependency-root manifest-dir dep-path)
                          norm-rest))))))]))))))

;: Parent directory of a directory path, or no-path at the top. `dirname`
;: returns a path *including* its trailing separator, so a trailing separator
;: is stripped first to make the walk-up progress (e.g. `src/` -> ``, the cwd).
(define (compiler-load-parent-dir [dir : String]) : CompilerLoadMaybePath
  (let
    [n : i64 (string.string-length dir)]
    (if (= n 0)
      (CompilerLoadNoPath)
      (let
        [trimmed : String
          (if (compiler-load-path-separator? (string.string-ref dir (- n 1)))
            (string.substring dir 0 (- n 1))
            (string.copy (& dir)))]
        [parent : String (compiler-load-dirname trimmed)]
        (if (or
          (string.eq parent dir)
          (=
            (fs.path-unc-anchor-end (& trimmed))
            (string.string-length (& trimmed)))
          (and (string.eq parent "") (fs.path-absolute? (& dir))))
          (CompilerLoadNoPath)
          (CompilerLoadSomePath parent))))))

;: Walk up from `dir` looking for `typelisp.pkg`. A relative climb keeps
;: relative paths as it continues from the current directory toward the root.
(define (compiler-load-discover-manifest-up-to
  [dir : String]
  [boundary : (& str)]
  [fuel : i64]) : CompilerLoadMaybePath
  (if (<= fuel 0)
    (CompilerLoadNoPath)
    (let
      [candidate : String (str_cat.str-cat (string.copy dir) "typelisp.pkg")]
      (cond
        [(compiler-load-manifest-present? (& candidate))
          (CompilerLoadSomePath candidate)]
        [(and
            (> (string.string-length boundary) 0)
            (string.eq (compiler-load-normalize-path (& dir)) boundary))
          (CompilerLoadNoPath)]
        [(or (string.eq dir "") (fs.path-normalized-escapes? (& dir)))
          (match (compiler-load-parent-dir
            (compiler-load-dirname
              (& (compiler-load-canonical-path (& candidate)))))
            [(CompilerLoadNoPath) (CompilerLoadNoPath)]
            [(CompilerLoadSomePath _)
              (compiler-load-discover-manifest-up-to
                (str_cat.str-cat dir "../")
                boundary
                (- fuel 1))])]
        [else
          (match (compiler-load-parent-dir dir)
            [(CompilerLoadNoPath) (CompilerLoadNoPath)]
            [(CompilerLoadSomePath parent)
              (compiler-load-discover-manifest-up-to parent boundary (- fuel 1))])]))))

(define (compiler-load-discover-manifest-up [dir : String] [fuel : i64]) : CompilerLoadMaybePath
  (compiler-load-discover-manifest-up-to dir "" fuel))

(define (compiler-load-select-manifest-path
  [manifest-path : String]
  [has-manifest : bool]) : CompilerLoadMaybePath
  (if has-manifest
    (CompilerLoadSomePath manifest-path)
    (compiler-load-discover-manifest-up "" 256)))

;: Discover the nearest `typelisp.pkg` at or above the importer's directory.
(define (compiler-load-discover-manifest [start-path : (& str)]) : CompilerLoadMaybePath
  (let
    [dir : String (compiler-load-dirname start-path)]
    (if (fs.path-normalized-escapes? (& (compiler-load-normalize-path (& dir))))
      (compiler-load-discover-manifest-up
        (compiler-load-dirname (& (compiler-load-canonical-path start-path)))
        256)
      (compiler-load-discover-manifest-up dir 256))))

;: The provider of a source no physical path names: a synthetic `<...>` path,
;: a `tli:` catalog name, or none. It is the provider of no other source, not
;: even itself (#8733); the (:opaque) check keys such a source by its own
;: source instead (`tc-opaque-provider-key`, #9293).
(define (compiler-load-provider-unknown) : i64
  -1)

;: The provider of every stdlib source: the embedded copy, a `--stdlib-root`,
;: or a hydrated stdlib `.tli`.
(define (compiler-load-provider-stdlib) : i64
  -2)

;: The provider shared by sources with no `typelisp.pkg` at or above them.
(define (compiler-load-provider-no-package) : i64
  -3)

;: STATE's stdlib roots with canonical ROOT added once, in STATE's provenance
;: arena. A ROOT already present allocates nothing in the provenance arena.
(define (compiler-load-note-stdlib-root!
  [state : (& state CompilerLoadSessionState)]
  [root : (& str)]) : unit
  (let
    [canonical : String
      (if (> (string.string-length (& state.invocation-paths.cwd)) 0)
        (compiler-load-canonical-path-at (& state.invocation-paths.cwd) root)
        (compiler-load-canonical-path root))]
    [count : i64
      (array-length (& (array-ref state.embedded-stdlib-provenance.roots 0)))]
    (unless
      (any? [index (iterator.range 0 count)]
        (string.eq
          (&
            (array-ref
              (array-ref state.embedded-stdlib-provenance.roots 0)
              index))
          (& canonical)))
      (in-arena
        (unsafe
          (arena.from-raw-handle
            (compiler-load-session-state-embedded-provenance-arena state)))
        (let
          [grown : (__tl_dyn-array String) (__tl_make-array String (+ count 1))]
          (for [index (iterator.range 0 count)]
            (set!
              (array-ref grown index)
              (string.copy
                (&
                  (array-ref
                    (array-ref state.embedded-stdlib-provenance.roots 0)
                    index)))))
          (set! (array-ref grown count) (string.copy (& canonical)))
          (owned_view.compiler-owned-cell-set!
            state.embedded-stdlib-provenance.roots
            0
            grown))))))

;: Note ROOT, when not empty, as a stdlib provider root of STATE, in its
;: provenance arena.
(define (compiler-load-session-state-note-stdlib-root!
  [state : (& state CompilerLoadSessionState)]
  [root : (& str)]) : unit
  (when
    (> (string.string-length root) 0)
    (compiler-load-note-stdlib-root! state root)))

;: Note each configured stdlib root, ROOTS (`--stdlib-root`) and
;: `TYPELISP_STDLIB_ROOT`, as a stdlib provider root of STATE (#8733), whether
;: or not a stdlib module is read from it: a prebuilt stdlib serves those
;: modules without reading the root. Roots are canonicalized once when noted.
(define (compiler-load-session-state-note-configured-stdlib-roots!
  [state : (& state CompilerLoadSessionState)]
  [roots : (& svec.Vec)]) : unit
  (for [index (iterator.range 0 (svec.len roots))]
    (compiler-load-session-state-note-stdlib-root!
      state
      (& (svec.get roots index ""))))
  (compiler-load-session-state-note-stdlib-root!
    state
    (& state.invocation-paths.stdlib-fallback)))

;: Snapshot the verified stdlib provider roots currently noted on the active
;: session as owned strings, so an intra-file intern reset can restore them
;: without retaining pre-reset intern IDs.
(define (compiler-load-session-stdlib-roots-snapshot) : svec.Vec
  (let
    [cell : (__tl_dyn-array (__tl_dyn-array String))
      (unsafe
        (ptr-read
          (ptr-addr-of
            compiler-load-active-session-state.embedded-stdlib-provenance.roots)))]
    [count : i64 (array-length (& (array-ref cell 0)))]
    [out : svec.Vec (svec.with-capacity count)]
    (for [index (iterator.range 0 count)]
      (svec.push-ref!
        (&mut out)
        (string.copy (& (array-ref (array-ref cell 0) index)))))
    out))

;: Re-note verified stdlib provider roots on the active session after an
;: intra-file intern reset.
(define (compiler-load-session-restore-stdlib-roots!
  [roots : (& roots svec.Vec)]) : unit
  (for [index (iterator.range 0 (svec.len roots))]
    (compiler-load-session-state-note-stdlib-root!
      (& compiler-load-active-session-state)
      (& (svec.get roots index "")))))

;: Whether canonical SOURCE lies under an explicitly configured stdlib root of
;: this session (`--stdlib-root` / `TYPELISP_STDLIB_ROOT`) (#8733, #11186).
;: Unconfigured `stdlib/` directories are never promoted into `roots`, even if
;: a single file inside them matches the embedded stdlib.
(define (compiler-load-under-stdlib-root? [source : (& str)]) : bool
  (let
    [cell : (__tl_dyn-array (__tl_dyn-array String))
      (unsafe
        (ptr-read
          (ptr-addr-of
            compiler-load-active-session-state.embedded-stdlib-provenance.roots)))]
    (any? [index (iterator.range 0 (array-length (& (array-ref cell 0))))]
      (source_overlay.compiler-source-path-under?
        (& (array-ref (array-ref cell 0) index))
        source))))

(define (compiler-load-embedded-stdlib-provenance-path [path : (& str)]) : String
  (str_cat.str-cat "<embedded-stdlib>:" (compiler-load-normalize-path path)))

(define (compiler-load-strip-embedded-stdlib-provenance-prefix [path : (& str)]) : String
  (if (compiler-load-string-prefix-at? path "<embedded-stdlib>:" 0)
    (string.substring path 18 (- (string.string-length path) 18))
    (string.copy path)))

;: Origin code (`compiler-load-stdlib-origin-trusted` or
;: `compiler-load-stdlib-origin-embedded`, else 0) for an authenticated
;: `<embedded-stdlib>:stdlib/<suffix>` provenance path (#8733, #11186). The
;: prefix separates embedded stdlib declarations from disk files at the same
;: logical spelling. On Linux, reject any existing disk file with that literal
;: name to prevent spoofing; Windows forbids `<`, `>`, `:` in filenames.
(define (compiler-load-embedded-stdlib-provenance-origin [path : (& str)]) : i64
  (if (and
    (compiler-load-string-prefix-at? path "<embedded-stdlib>:" 0)
    (cfg windows true (not (io.file-exists? (string.copy path)))))
    (let
      [inner : String
        (string.substring path 18 (- (string.string-length path) 18))]
      (if (and
        (compiler-load-stdlib-import? (& inner))
        (string.eq (& inner) (& (compiler-load-normalize-path (& inner)))))
        (let
          [module-ids : sym_i64_env.SymI64Env
            (array-ref
              (unsafe
                (ptr-read
                  (ptr-addr-of
                    compiler-load-active-session-state.embedded-stdlib-provenance.module-ids)))
              0)]
          (match (ci.intern-lookup
            (compiler-load-canonical-module-id-from-path (& inner)))
            [(InternLookupFound id)
              (sym_i64_env.sym-i64-lookup-id-or (& module-ids) id 0)]
            [(InternLookupMissing) 0]))
        0))
    0))

(define (compiler-load-embedded-stdlib-provenance-path? [path : (& str)]) : bool
  (> (compiler-load-embedded-stdlib-provenance-origin path) 0))

;: Stamp every `stdlib/...` declaration in PATHS hydrated from the embedded
;: prelude surface with its `<embedded-stdlib>:stdlib/...` provenance ID and
;: note its trusted embedded origin on STATE (#11186).
(define (compiler-load-session-state-stamp-embedded-prelude-paths!
  [state : (& state CompilerLoadSessionState)]
  [paths : ast.AstDeclPathList]) : ast.AstDeclPathList
  (let
    [count : i64 (ast.ast-decl-path-list-len (& paths))]
    [out : ast.AstDeclPathList (ast.ast-decl-path-list-with-capacity count)]
    [last-prov-id : i64 -1]
    [last-stamped-id : i64 -1]
    (for [index (iterator.range 0 count)]
      (let
        [prov-id : i64
          (ast.ast-decl-path-list-provenance-id
            (& paths)
            index
            cbi.compiler-builtin-id-fix-empty)]
        [stamped-id : i64
          (if (= prov-id last-prov-id)
            last-stamped-id
            (let
              [next-id : i64
                (if (and (>= prov-id 0) (ci.intern-renderable-id? prov-id))
                  (let
                    [prov-path : String (ci.intern-str prov-id)]
                    (cond
                      [(compiler-load-string-prefix-at?
                          (& prov-path)
                          "<embedded-stdlib>:"
                          0)
                        (let
                          [inner : String
                            (compiler-load-strip-embedded-stdlib-provenance-prefix
                              (& prov-path))]
                          (compiler-load-session-state-note-embedded-module!
                            state
                            (& inner))
                          prov-id)]
                      [(compiler-load-stdlib-import? (& prov-path))
                        (let
                          [normalized : String
                            (compiler-load-normalize-path (& prov-path))]
                          (compiler-load-session-state-note-embedded-module!
                            state
                            (& normalized))
                          (compiler-load-source-path-id
                            (&
                              (compiler-load-embedded-stdlib-provenance-path
                                (& normalized)))))]
                      [else prov-id]))
                  prov-id)]
              (set! last-prov-id prov-id)
              (set! last-stamped-id next-id)
              next-id))]
        (ast.ast-decl-path-list-push-with-owner-and-provenance-id
          (&mut out)
          (ast.ast-decl-path-list-get (& paths) index "")
          (ast.ast-decl-path-list-owner-id
            (& paths)
            index
            cbi.compiler-builtin-id-fix-empty)
          stamped-id)))
    out))

;: Record every `<embedded-stdlib>:...` provenance ID present in PATHS after
;: reusing a cached prelude (#8733, #11186).
(define (compiler-load-session-state-note-embedded-stdlib-paths!
  [state : (& state CompilerLoadSessionState)]
  [paths : (& ast.AstDeclPathList)]) : unit
  (let
    [count : i64 (ast.ast-decl-path-list-len paths)]
    [last-prov-id : i64 -1]
    (for [index (iterator.range 0 count)]
      (let
        [prov-id : i64 (ast.ast-decl-path-list-provenance-id paths index -1)]
        (when
          (and (>= prov-id 0) (!= prov-id last-prov-id))
          (set! last-prov-id prov-id)
          (let
            [prov-path : String (ci.intern-str prov-id)]
            (when
              (compiler-load-string-prefix-at?
                (& prov-path)
                "<embedded-stdlib>:"
                0)
              (let
                [inner : String
                  (compiler-load-strip-embedded-stdlib-provenance-prefix
                    (& prov-path))]
                [embedded-paths : sym_i64_env.SymI64Env
                  (array-ref
                    state.embedded-stdlib-provenance.embedded-source-paths
                    0)]
                [already-noted? : bool
                  (match (ci.intern-lookup (string.copy (& inner)))
                    [(InternLookupFound id)
                      (sym_i64_env.sym-i64-contains-id (& embedded-paths) id)]
                    [(InternLookupMissing) false])]
                (unless
                  already-noted?
                  (compiler-load-session-state-note-stdlib-origin!
                    state
                    (& inner)
                    true))))))))))

;: Whether PATH names a module the embedded stdlib serves (#8733): either an
;: authenticated `<embedded-stdlib>:stdlib/<suffix>` provenance path, or a
;: canonical `stdlib/<suffix>` display path (never `./stdlib/...`) for an
;: embedded suffix loaded from the image (or an identical disk copy) this
;: session. Provider checks use `compiler-load-embedded-stdlib-provenance-path?`
;: so user disk files at `stdlib/...` cannot spoof embedded stdlib provenance.
(define (compiler-load-embedded-stdlib-path-origin [path : (& str)]) : i64
  (let
    [provenance-origin : i64
      (compiler-load-embedded-stdlib-provenance-origin path)]
    (if (> provenance-origin 0)
      provenance-origin
      (let
        [normalized : String (compiler-load-normalize-path path)]
        [module-ids : sym_i64_env.SymI64Env
          (array-ref
            (unsafe
              (ptr-read
                (ptr-addr-of
                  compiler-load-active-session-state.embedded-stdlib-provenance.module-ids)))
            0)]
        (if (and
          (string.eq path (& normalized))
          (compiler-load-embedded-stdlib-contains-path? (& normalized)))
          (match (ci.intern-lookup
            (compiler-load-canonical-module-id-from-path (& normalized)))
            [(InternLookupFound id)
              (sym_i64_env.sym-i64-lookup-id-or (& module-ids) id 0)]
            [(InternLookupMissing) 0])
          0)))))

(define (compiler-load-embedded-stdlib-provider-path? [path : (& str)]) : bool
  (> (compiler-load-embedded-stdlib-path-origin path) 0))

(defenum CompilerLoadCanonicalSource
  (CanonicalDisk String)
  (CanonicalEmbedded String)
  (CanonicalUnavailable io.IoError))

;; Read canonical text for a path from the current resolved declaration graph.
;; The equivalent-disk proof admits macros but cannot supply source prose.
;; Prelude paths are logical and may designate a separately resolved root file.
(define (compiler-load-canonical-source [path : (& str)])
  (:cold) : CompilerLoadCanonicalSource
  (let
    [normalized : String (compiler-load-normalize-path path)]
    [state : CompilerLoadSessionState (compiler-load-serial-test-session-state)]
    [embedded? : bool
      (match (ci.intern-lookup (string.copy (& normalized)))
        [(InternLookupFound id)
          (sym_i64_env.sym-i64-contains-id
            (&
              (array-ref
                state.embedded-stdlib-provenance.embedded-source-paths
                0))
            id)]
        [(InternLookupMissing) false])]
    (if embedded?
      (match (ces.compiler-embedded-stdlib-lookup-view
        (compiler-load-stdlib-suffix (& normalized))
        true)
        [(CompilerEmbeddedStdlibSomeSource text) (CanonicalEmbedded text)]
        [(CompilerEmbeddedStdlibNoSource)
          (CanonicalUnavailable (IoNotFound (string.copy path)))])
      (match (compiler-load-session-state-try-read-source-text
        (& state)
        (& (compiler-load-prelude-source-path (& normalized) false)))
        [(OkIoString text) (CanonicalDisk text)]
        [(ErrIoString error) (CanonicalUnavailable error)]))))

;: Record a `<tli-stdlib>:...` provenance ID hydrated from a prebuilt stdlib
;: `.tli` in STATE's provenance arena (#8733).
(define (compiler-load-session-state-note-tli-stdlib-provenance-id!
  [state : (& state CompilerLoadSessionState)]
  [provenance-id : i64]) : unit
  (when
    (>= provenance-id 0)
    (let
      [ids : sym_i64_env.SymI64Env
        (owned_view.compiler-owned-element-view
          state.embedded-stdlib-provenance.tli-stdlib-provenance-ids
          0)]
      (unless
        (sym_i64_env.sym-i64-contains-id ids provenance-id)
        (in-arena
          (unsafe
            (arena.from-raw-handle
              (compiler-load-session-state-embedded-provenance-arena state)))
          (owned_view.compiler-owned-cell-set!
            state.embedded-stdlib-provenance.tli-stdlib-provenance-ids
            0
            (sym_i64_env.sym-i64-bind-id ids provenance-id 1)))))))

;: Record every `<tli-stdlib>:...` provenance ID present in PATHS after
;: hydrating a `.tli` closure (#8733).
(define (compiler-load-session-state-note-tli-stdlib-paths!
  [state : (& state CompilerLoadSessionState)]
  [paths : (& ast.AstDeclPathList)]) : unit
  (let
    [count : i64 (ast.ast-decl-path-list-len paths)]
    [last-prov-id : i64 -1]
    (for [index (iterator.range 0 count)]
      (let
        [prov-id : i64 (ast.ast-decl-path-list-provenance-id paths index -1)]
        (when
          (and (>= prov-id 0) (!= prov-id last-prov-id))
          (set! last-prov-id prov-id)
          (when
            (compiler-load-string-prefix-at?
              (& (ci.intern-str prov-id))
              "<tli-stdlib>:"
              0)
            (compiler-load-session-state-note-tli-stdlib-provenance-id!
              state
              prov-id)))))))

;: Whether PATH is the provenance path of a stdlib module hydrated from a
;: prebuilt stdlib `.tli` in this session (#8733). The `<tli-stdlib>:` prefix
;: separates hydrated stdlib declarations from disk files. On Linux, reject
;: any existing disk file with that literal name to prevent spoofing. Windows
;: rejects the prefix's characters in filenames, so there is no disk collision
;: to check. The session registry authenticates the name on both hosts.
(define (compiler-load-tli-stdlib-provider-path? [path : (& str)]) : bool
  (and
    (compiler-load-string-prefix-at? path "<tli-stdlib>:" 0)
    (cfg windows true (not (io.file-exists? (string.copy path))))
    (let
      [ids : sym_i64_env.SymI64Env
        (array-ref
          (unsafe
            (ptr-read
              (ptr-addr-of
                compiler-load-active-session-state.embedded-stdlib-provenance.tli-stdlib-provenance-ids)))
          0)]
      (match (ci.intern-lookup (string.copy path))
        [(InternLookupFound id) (sym_i64_env.sym-i64-contains-id ids id)]
        [(InternLookupMissing) false]))))

(define (compiler-load-stdlib-provider-path? [path : (& str)]) : bool
  (or
    (compiler-load-tli-stdlib-provider-path? path)
    (compiler-load-embedded-stdlib-provenance-path? path)
    (and
      (not (compiler-load-synthetic-provenance-path? path))
      (compiler-load-under-stdlib-root? (& (compiler-load-canonical-path path))))))

;: The provider of the source at physical PATH (#8733): stdlib, else the
;: interned canonical directory of the nearest `typelisp.pkg` at or above it
;: (the root package or the dependency package that holds the file, as import
;: resolution reads it), else no package. The answer depends only on where the
;: file lies, never on the `(module ...)` it declares. A hydrated package
;: `.tli` names its declarations by their physical path under the canonical
;: package root, so it has the provider of the same package loaded from source.
(define (compiler-load-provider-id-for-path [path : (& str)]) : i64
  (cond
    [(compiler-load-tli-stdlib-provider-path? path)
      (compiler-load-provider-stdlib)]
    [(compiler-load-embedded-stdlib-provenance-path? path)
      (compiler-load-provider-stdlib)]
    [(or
        (= (string.string-length path) 0)
        (compiler-load-string-prefix-at? path "<" 0)
        (compiler-load-string-prefix-at? path "tli:" 0))
      (compiler-load-provider-unknown)]
    [else
      (let
        [source : String (compiler-load-canonical-path path)]
        (if (compiler-load-under-stdlib-root? (& source))
          (compiler-load-provider-stdlib)
          ;; The walk ends at the cwd's manifest once it passes the filesystem
          ;; root; only a manifest above SOURCE itself names its provider.
          (match (compiler-load-discover-manifest (& source))
            [(CompilerLoadSomePath manifest)
              (if (fs.path-absolute? (& manifest))
                (ci.intern
                  (source_overlay.compiler-source-path-fold
                    (&
                      (compiler-load-canonical-path
                        (& (compiler-load-dirname (& manifest)))))))
                (compiler-load-provider-no-package))]
            [(CompilerLoadNoPath) (compiler-load-provider-no-package)])))]))

;: Resolve a `pkg:<alias>/...` import by discovering and parsing the nearest
;: `typelisp.pkg` relative to the importer, then resolving against its deps.
;: Missing manifests fall back to the raw import path. A manifest that
;: cannot be read or parsed reports its diagnostic at the declaring file.
(define (compiler-load-resolve-pkg-import-from-disk
  [importer-path : (& str)]
  [import-path : String]) : ResultPkgResolve
  (match (compiler-load-discover-manifest importer-path)
    [(CompilerLoadNoPath) (Ok import-path)]
    [(CompilerLoadSomePath manifest-path)
      (match (compiler-load-read-manifest (& manifest-path))
        [(Err diag) (ManifestError diag)]
        [(Ok manifest)
          (compiler-load-resolve-pkg-import
            import-path
            (compiler-load-dirname manifest-path)
            (& manifest.deps))])]))