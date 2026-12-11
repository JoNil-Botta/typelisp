;; Standalone interface hydration. Callers open and use the catalog within a
;; dedicated with-arena extent. Only projected semantic ids can escape it.
(import compiler_tli_types as tli)
(import compiler_tli_codec as codec)
(import compiler_abi as cabi)
(import compiler_ast_types as ast)
(import compiler_cfg_core as cfg_core)
(import compiler_embedded_stdlib as ces)
(import compiler_float as cfloat)
(import compiler_intern as intern)
(import compiler_intern_state as intern_state)
(import compiler_surface_ast as surface_ast)
(import compiler_surface_identity as surface_identity)
(import compiler_symbols as csym)
(import tlci_core as tlci)
(import sym_i64_env)
(import stdlib.arena)
(import stdlib.byte_buf)
(import stdlib.byte_buf_core as buf)
(import stdlib.byte_le as le)
(import stdlib.crypto_sha256 as sha256)
(import stdlib.hashmap)
(import stdlib.io)
(import (hashmap.hashmap i64 i64) as tli_i64_map)
(import (hashmap.hashmap String i64) as tli_str_map)
(import stdlib.iterator)
(import stdlib.math)
(import stdlib.sort)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.string)
(import stdlib.vector)
(import (vector.vector i64) as tli_i64_vec)
(import (vector.vector String) as tli_svec)

(defstruct TliCatalog
  (directory codec.TliDirectory)
  (cfg-digest (Array u8 32))
  (records (__tl_dyn-array tli.TliModuleRecord))
  (states (__tl_dyn-array i64))
  (stack (__tl_dyn-array i64))
  (next-edge (__tl_dyn-array i64))
  (startup-order (__tl_dyn-array i64))
  (ready-count i64)
  (owned-bytes i64)
  (failed bool))

(defenum TliCatalogResult
  (Ok TliCatalog)
  (Err tli.TliDecodeFailure))

(defenum TliHydrateResult
  (Ok i64)
  (Err tli.TliDecodeFailure))

(define (tli-catalog-open-directory
  [bytes : (& bytes (__tl_dyn-array u8))]
  [build : (& build str)]
  [target : (& target str)]) : codec.TliDirectoryResult
  (codec.tli-decode-directory-for bytes build target codec.TliTrust.Verify))

(define (tli-catalog-open-from-directory
  [directory-result : codec.TliDirectoryResult]
  [cfg-digest : (& (Array u8 32))]) : TliCatalogResult
  (match directory-result
    [(Err failure) (Err failure)]
    [(Ok directory)
      (let
        [count : i64 (array-length directory.entries)]
        [owned : i64
          (+
            directory.owned-bytes
            80
            (* count (+ 32 (comptime (size-of (type tli.TliModuleRecord))))))]
        (if (> owned codec.tli-max-owned-bytes)
          (Err
            (tli.TliDecodeFailure
              (tli.TliDecodeError.Limit)
              0
              "TLI catalog exceeds the owned-byte limit"))
          (Ok
            (TliCatalog
              directory
              (deref cfg-digest)
              (__tl_make-array tli.TliModuleRecord count)
              (__tl_make-array i64 count)
              (__tl_make-array i64 count)
              (__tl_make-array i64 count)
              (__tl_make-array i64 count)
              0
              owned
              false))))]))

(define (tli-catalog-open
  [bytes : (& bytes (__tl_dyn-array u8))]
  [build : (& build str)]
  [target : (& target str)]
  [cfg-digest : (& (Array u8 32))]) : TliCatalogResult
  (tli-catalog-open-from-directory
    (tli-catalog-open-directory bytes build target)
    cfg-digest))

(define (tli-catalog-open-lazy
  [bytes : (& bytes (__tl_dyn-array u8))]
  [build : (& build str)]
  [target : (& target str)]
  [cfg-digest : (& (Array u8 32))]) : TliCatalogResult
  (tli-catalog-open-from-directory
    (codec.tli-decode-directory-for bytes build target codec.TliTrust.Lazy)
    cfg-digest))

(define (tli-catalog-ready-count [catalog : (& TliCatalog)]) : i64
  (if catalog.failed
    0
    catalog.ready-count))

(cfg
  test
  (define (tli-catalog-owned-bytes [catalog : (& TliCatalog)]) : i64
    catalog.owned-bytes))

(define (tli-catalog-find
  [directory : (& directory codec.TliDirectory)]
  [name : (& name str)]) : i64
  (let
    [first : i64 0]
    [last : i64 (array-length directory.entries)]
    (while (< first last)
      (let
        [mid : i64 (+ first (/ (- last first) 2))]
        [candidate (& (array-ref directory.entries mid).name)]
        (cond
          [(string.eq name candidate) (return mid)]
          [(sort.string-less-borrowed? name candidate) (set! last mid)]
          [else (set! first (+ mid 1))])))
    -1))

(define (tli-catalog-fail!
  [failed : (&mut bool)]
  [kind : tli.TliDecodeError]
  [offset : i64]
  [message : String]) : TliHydrateResult
  (set! (deref failed) true)
  (Err (tli.TliDecodeFailure kind offset message)))

;; Postorder DFS over the directory. Pending rows are never exposed, even
;; when their own digest and cfg have already passed. The directory bounds
;; the explicit stack regardless of import depth in the input.
(define (tli-catalog-hydrate-inner!
  [catalog : (&mut catalog TliCatalog)]
  [name : (& name str)]
  [check-cfg? : bool]) : TliHydrateResult
  (when
    catalog.failed
    (return
      (Err
        (tli.TliDecodeFailure
          (tli.TliDecodeError.UnknownTag)
          0
          "TLI catalog has a previously rejected record"))))
  (let
    [root : i64 (tli-catalog-find (& catalog.directory) name)]
    (when
      (< root 0)
      (return
        (Err
          (tli.TliDecodeFailure
            (tli.TliDecodeError.UnknownTag)
            0
            "TLI module is missing from the directory"))))
    (when (= (array-ref catalog.states root) 2) (return (Ok root)))
    (let
      [depth : i64 1]
      (set! (array-ref catalog.stack 0) root)
      (while (> depth 0)
        (let
          [top : i64 (- depth 1)]
          [index : i64 (array-ref catalog.stack top)]
          [offset : i64
            (array-ref catalog.directory.entries index).record-offset]
          (when
            (= (array-ref catalog.states index) 0)
            (match (codec.tli-decode-record-at
              (& catalog.directory)
              index
              catalog.owned-bytes)
              [(Err failure)
                (set! catalog.failed true)
                (return (Err failure))]
              [(Ok record used)
                (when
                  (and
                    check-cfg?
                    (not
                      (codec.tli-digest-eq?
                        (& record.cfg-fingerprint-sha256)
                        (& catalog.cfg-digest))))
                  (return
                    (tli-catalog-fail!
                      (&mut catalog.failed)
                      (tli.TliDecodeError.CfgFingerprintMismatch)
                      (+ offset 40)
                      "TLI configuration fingerprint mismatch")))
                (set! (array-ref catalog.records index) record)
                (set! catalog.owned-bytes used)
                (set! (array-ref catalog.states index) 1)
                (set! (array-ref catalog.next-edge top) 0)]))
          (let
            [next : i64 (array-ref catalog.next-edge top)]
            (if (=
              next
              (array-length (array-ref catalog.records index).imports))
              (begin
                (set! (array-ref catalog.states index) 2)
                (set!
                  (array-ref catalog.startup-order catalog.ready-count)
                  index)
                (+= catalog.ready-count 1)
                (-= depth 1))
              (let
                [dependency : i64
                  (tli-catalog-find
                    (& catalog.directory)
                    (&
                      (array-ref (array-ref catalog.records index).imports next).module-name))]
                (when
                  (< dependency 0)
                  (return
                    (tli-catalog-fail!
                      (&mut catalog.failed)
                      (tli.TliDecodeError.UnknownTag)
                      offset
                      "TLI import is missing from the directory")))
                (unless
                  (codec.tli-digest-eq?
                    (&
                      (array-ref (array-ref catalog.records index).imports next).interface-sha256)
                    (&
                      (array-ref catalog.directory.entries dependency).module-sha256))
                  (return
                    (tli-catalog-fail!
                      (&mut catalog.failed)
                      (tli.TliDecodeError.DigestMismatch)
                      offset
                      "TLI import SHA-256 mismatch")))
                (+= (array-ref catalog.next-edge top) 1)
                (match (array-ref catalog.states dependency)
                  [0
                    (set! (array-ref catalog.stack depth) dependency)
                    (+= depth 1)]
                  [1
                    (return
                      (tli-catalog-fail!
                        (&mut catalog.failed)
                        (tli.TliDecodeError.UnknownTag)
                        offset
                        "TLI import cycle"))]
                  [_ unit]))))))
      (Ok root))))

(defenum TliCatalogRecord
  (:lifetimes catalog)
  (Some (& catalog tli.TliModuleRecord))
  (None))

(define (tli-catalog-hydrate!
  [catalog : (&mut catalog TliCatalog)]
  [name : (& name str)]) : TliHydrateResult
  (tli-catalog-hydrate-inner! catalog name true))

;; CLI preflight precedes the compile job's effective cfg selection. Consume
;; this catalog so records verified here never enter the job's cfg cache.
(define (tli-catalog-check-prelude [catalog : TliCatalog]) : TliHydrateResult
  (tli-catalog-hydrate-inner! (&mut catalog) "stdlib.core_macros" false))

;; Transfer decoded storage without pre-marking any multi-catalog traversal
;; states. The multi-catalog still walks pins and computes its own postorder.
(define (tli-catalog-decoded-flags [catalog : (& TliCatalog)]) : (__tl_dyn-array
    bool)
  (let
    [count : i64 (array-length catalog.states)]
    [decoded : (__tl_dyn-array bool) (__tl_make-array bool count)]
    (for [i (iterator.range 0 count)]
      (set! (array-ref decoded i) (= (array-ref catalog.states i) 2)))
    decoded))

(define (tli-catalog-record [catalog : (& catalog TliCatalog)] [index : i64]) : (TliCatalogRecord
    catalog)
  (if (and
    (not catalog.failed)
    (>= index 0)
    (< index (array-length catalog.states))
    (= (array-ref catalog.states index) 2))
    (Some (& (array-ref catalog.records index)))
    None))

(define (tli-catalog-startup-symbols [catalog : (& TliCatalog)]) : (__tl_dyn-array
    i64)
  (let
    [count : i64 0]
    (when catalog.failed (return (__tl_make-array i64 0)))
    (for [position (iterator.range 0 catalog.ready-count)]
      (+=
        count
        (array-length
          (array-ref catalog.records (array-ref catalog.startup-order position)).global-inits)))
    (let
      [symbols : (__tl_dyn-array i64) (__tl_make-array i64 count)]
      [next : i64 0]
      (for [position (iterator.range 0 catalog.ready-count)]
        (let
          [module-index : i64 (array-ref catalog.startup-order position)]
          [count : i64
            (array-length (array-ref catalog.records module-index).global-inits)]
          (for [index (iterator.range 0 count)]
            (set!
              (array-ref symbols next)
              (tli-hydrate-name
                (&
                  (array-ref
                    (array-ref catalog.records module-index).global-inits
                    index))))
            (+= next 1))))
      symbols)))

(define (tli-hydrate-name [text : (& str)]) : i64
  (intern.intern-slice text 0 (string.string-length text)))

;; `known-id` is the intern id of `known`. Equal text would intern to it again,
;; so the probe is skipped; intern order is unchanged.
(define (tli-hydrate-name-or-known
  [text : (& str)]
  [known : (& str)]
  [known-id : i64]) : i64
  (if (string.eq text known)
    known-id
    (tli-hydrate-name text)))

(define (tli-hydrate-nominal-name [name : (& str)]) : i64
  (ast.ast-nominal-name-id-key (tli-hydrate-name name)))

(define (tli-hydrate-lifetimes [names : (& names (__tl_dyn-array String))]) : ast.AstLifetimeList
  (let
    [out : ast.AstLifetimeList
      (ast.ast-lifetime-list-with-capacity (array-length names))]
    (for [index (iterator.range 0 (array-length names))]
      (ast.ast-lifetime-list-push
        (&mut out)
        (tli-hydrate-name (& (array-ref names index)))))
    out))

(define (tli-hydrate-type-list [types : (& types (__tl_dyn-array tli.TliType))]) : ast.AstTypeList
  (let
    [out : ast.AstTypeList
      (ast.ast-type-list-with-capacity (array-length types))]
    (for [index (iterator.range 0 (array-length types))]
      (ast.ast-type-list-push
        (&mut out)
        (tli-hydrate-type-id (& (array-ref types index)))))
    out))

;; The list id of the hydrated `types`, interned where `ty-node-push` appends.
(define (tli-hydrate-type-list-id
  [types : (& types (__tl_dyn-array tli.TliType))]) : i64
  (let
    [list : ast.AstTypeList (tli-hydrate-type-list types)]
    (ast.ty-node-list-intern (& list.slots) list.len)))

(define (tli-hydrate-type-id [ty : (& tli.TliType)]) : i64
  (ast.ty-node-push (& (tli-hydrate-type ty))))

(define (tli-hydrate-type [ty : (& tli.TliType)]) : ast.AstType
  (match ty
    [(I64) (ast.AstType.I64)]
    [(I32) (ast.AstType.I32)]
    [(I16) (ast.AstType.I16)]
    [(I8) (ast.AstType.I8)]
    [(U64) (ast.AstType.U64)]
    [(U32) (ast.AstType.U32)]
    [(U16) (ast.AstType.U16)]
    [(U8) (ast.AstType.U8)]
    [(F64) (ast.AstType.F64)]
    [(F32) (ast.AstType.F32)]
    [(Bool) (ast.AstType.Bool)]
    [(Char) (ast.AstType.Char)]
    [(String) (ast.AstType.String)]
    [(Str) (ast.AstType.Str)]
    [(Bytes) (ast.AstType.Bytes)]
    [(Unit) (ast.AstType.Unit)]
    [(Never) (ast.AstType.Never)]
    [(Expr) (ast.AstType.Expr)]
    [(ExprList) (ast.AstType.ExprList)]
    [(Func args ret)
      (ast.AstType.Func
        (tli-hydrate-type-list-id args)
        (tli-hydrate-type-id (& (deref ret))))]
    [(Tuple items) (ast.AstType.Tuple (tli-hydrate-type-list-id items))]
    [(Array elem len)
      (ast.AstType.Array (tli-hydrate-type-id (& (deref elem))) len)]
    [(DynArray elem)
      (ast.AstType.DynArray (tli-hydrate-type-id (& (deref elem))))]
    [(Box elem) (ast.AstType.Box (tli-hydrate-type-id (& (deref elem))))]
    [(Region life inner)
      (ast.AstType.Region
        (tli-hydrate-name life)
        (tli-hydrate-type-id (& (deref inner))))]
    [(Ref life inner)
      (ast.AstType.Ref
        (tli-hydrate-name life)
        (tli-hydrate-type-id (& (deref inner))))]
    [(MutRef life inner)
      (ast.AstType.MutRef
        (tli-hydrate-name life)
        (tli-hydrate-type-id (& (deref inner))))]
    [(Invalidate life inner)
      (ast.ast-ty-invalidate-id
        (tli-hydrate-name life)
        (tli-hydrate-type-id (& (deref inner))))]
    [(Enum name) (ast.AstType.Enum (tli-hydrate-nominal-name name))]
    [(EnumArgs name lives)
      (ast.ast-ty-enum-args
        (tli-hydrate-nominal-name name)
        (tli-hydrate-lifetimes lives))]
    [(Struct name) (ast.AstType.Struct (tli-hydrate-nominal-name name))]
    [(StructArgs name lives)
      (ast.ast-ty-struct-args
        (tli-hydrate-nominal-name name)
        (tli-hydrate-lifetimes lives))]
    [(Var name) (ast.AstType.Var (tli-hydrate-nominal-name name))]
    [(VarArgs name lives)
      (ast.ast-ty-var-args
        (tli-hydrate-nominal-name name)
        (tli-hydrate-lifetimes lives))]
    [(Ptr elem) (ast.AstType.Ptr (tli-hydrate-type-id (& (deref elem))))]
    [(MutPtr elem) (ast.AstType.MutPtr (tli-hydrate-type-id (& (deref elem))))]
    [(Slice elem) (ast.AstType.Slice (tli-hydrate-type-id (& (deref elem))))]
    [(CFunc signature mode)
      (ast.AstType.CFunc
        (tli-hydrate-type-id (& (deref signature)))
        (match mode
          [0 (ast.AstCFunctionMode.Nullable)]
          [1 (ast.AstCFunctionMode.NonNull)]
          [2 (ast.AstCFunctionMode.UnsafeNullable)]
          [_ (ast.AstCFunctionMode.UnsafeNonNull)]))]))

(defenum TliHydratedCleanup
  (No)
  (Fn i64)
  (Owned))

(define (tli-hydrate-cleanup [row : (& tli.TliCleanup)]) : TliHydratedCleanup
  (match row
    [(No) No]
    [(Fn name) (Fn (tli-hydrate-name name))]
    [(Owned) Owned]))

(defstruct TliHydratedType
  (name i64)
  (module-name i64)
  (nominal-name i64)
  (flags i64)
  (size i64)
  (align i64)
  (repr-kind i64)
  (repr-align i64)
  (cleanup TliHydratedCleanup)
  (lifetimes ast.AstLifetimeList))

(define (tli-hydrate-type-decl [row : (& tli.TliTypeDecl)]) : TliHydratedType
  (let
    [name : i64 (tli-hydrate-name (& row.name))]
    [owner : i64 (tli-hydrate-name (& row.module-name))]
    [nominal : i64
      (if (= (string.string-length (& row.module-name)) 0)
        name
        (intern.intern-composite-pair-id owner name))]
    (TliHydratedType
      name
      owner
      nominal
      row.flags
      row.layout-size
      row.layout-align
      row.repr-kind
      row.repr-align
      (tli-hydrate-cleanup (& row.cleanup))
      (tli-hydrate-lifetimes (& row.lifetimes)))))

(defstruct TliHydratedFunction
  (name i64)
  (module-name i64)
  (link-symbol i64)
  (signature-id i64)
  (abi ast.AstExternAbi)
  (effect-flags i64))

;; `module-id` is the intern id of `module-name`, the owning record's name.
(define (tli-hydrate-function
  [row : (& tli.TliFnDecl)]
  [module-name : (& str)]
  [module-id : i64]) : TliHydratedFunction
  (let
    [count : i64 (array-length row.params)]
    [fixed-count : i64
      (if (= row.abi 3)
        (- count 1)
        count)]
    [params : ast.AstTypeList (ast.ast-type-list-with-capacity fixed-count)]
    (for [index (iterator.range 0 fixed-count)]
      (ast.ast-type-list-push
        (&mut params)
        (tli-hydrate-type-id (& (array-ref row.params index).ty))))
    (let
      [abi : ast.AstExternAbi
        (match row.abi
          [0 (ast.AstExternAbi.TypeLisp)]
          [1 (ast.AstExternAbi.C)]
          [2 (ast.AstExternAbi.CVarargsOpen)]
          [_
            (ast.AstExternAbi.CVarargsTyped
              (ast.ty-node-get
                (tli-hydrate-type-id (& (array-ref row.params fixed-count).ty))))])]
      [name-id : i64 (tli-hydrate-name (& row.name))]
      (TliHydratedFunction
        name-id
        (tli-hydrate-name-or-known (& row.module-name) module-name module-id)
        (tli-hydrate-name-or-known (& row.link-symbol) (& row.name) name-id)
        (ast.ty-node-push
          (&
            (ast.AstType.Func
              (ast.ty-node-list-intern (& params.slots) params.len)
              (tli-hydrate-type-id (& row.return-type)))))
        abi
        row.summary.effect-flags))))

(defstruct TliHydratedValue
  (name i64)
  (module-name i64)
  (link-symbol i64)
  (type-id i64)
  (flags i64)
  (is-extern bool))

(define (tli-hydrate-value [row : (& tli.TliValueDecl)]) : TliHydratedValue
  (TliHydratedValue
    (tli-hydrate-name (& row.name))
    (tli-hydrate-name (& row.module-name))
    (tli-hydrate-name (& row.link-symbol))
    (tli-hydrate-type-id (& row.ty))
    row.flags
    row.is-extern))

(defenum TliNativeMacro
  (Native i64 i64 u8)
  (Unavailable))

(define (tli-hydrate-str-lt? [a : (& str)] [b : (& str)]) : bool
  (let
    [na : i64 (string.string-length a)]
    [nb : i64 (string.string-length b)]
    [limit : i64
      (if (< na nb)
        na
        nb)]
    [i : i64 0]
    (while (< i limit)
      (let
        [ca : char (string.string-ref a i)]
        [cb : char (string.string-ref b i)]
        (when (!= ca cb) (return (< ca cb))))
      (+= i 1))
    (< na nb)))

;; Stdlib-affecting cfg atoms. Only these atoms can alter any declaration or
;; body in `stdlib/` (excluding `stdlib/tests/`), so unrelated user or tooling
;; `--cfg` flags (such as `selfhost-compile-manifest` or
;; `compiler-dependency-audit`) do not cause spurious `CfgFingerprintMismatch`
;; source-stdlib fallbacks.
(define (tli-hydrate-stdlib-cfg-atom? [name : (& str)]) : bool
  (or
    (string.eq name "linux")
    (string.eq name "windows")
    (string.eq name "unix")
    (tli-hydrate-string-starts-with? name "target-")
    (tli-hydrate-string-starts-with? name "os-")
    (string.eq name "test")
    (string.eq name "compile-profile")
    (string.eq name "compiler-arena-debug")
    (string.eq name "compiler-backtrace")
    (string.eq name "compiler-build-identity")
    (string.eq name "compiler-reborrow-bound")
    (string.eq name "compiler-float-mul-add-intrinsic")
    (string.eq name "embedded-stdlib-tlci")
    (string.eq name "fs-rooted-linux-test-hooks")
    (string.eq name "rooted-windows-test")
    (string.eq name "process-linux-test-hooks")
    (string.eq name "process-windows-test-hooks")))

(define (tli-hydrate-cfg-digest-from-active
  [active-names : (&mut active-names (__tl_dyn-array String))]
  [active-values : (&mut active-values (__tl_dyn-array i64))]
  [active-count : i64]) : (Array u8 32)
  ;; Insertion-sort active cfg entries by name.
  (for [i (iterator.range 1 active-count)]
    (let
      [key-name : String (string.copy (& (array-ref active-names i)))]
      [key-val : i64 (array-ref active-values i)]
      [j : i64 (- i 1)]
      (while (and
        (>= j 0)
        (tli-hydrate-str-lt? (& key-name) (& (array-ref active-names j))))
        (set!
          (array-ref active-names (+ j 1))
          (string.copy (& (array-ref active-names j))))
        (set! (array-ref active-values (+ j 1)) (array-ref active-values j))
        (-= j 1))
      (set! (array-ref active-names (+ j 1)) key-name)
      (set! (array-ref active-values (+ j 1)) key-val)))
  (let
    [out : buf.ByteBufBuilder (buf.byte-buf-builder-new)]
    (for [index (iterator.range 0 active-count)]
      (let
        [name : String (string.copy (& (array-ref active-names index)))]
        (le.push-u64! (&mut out) (string.string-length (& name)))
        (buf.byte-buf-builder-append-string (&mut out) name)
        (le.push-u64! (&mut out) (array-ref active-values index))))
    (let
      [owner : byte_buf.ByteBuf
        (byte_buf.from-array (buf.byte-buf-builder-finish-array (& out)))]
      (match (sha256.digest (byte_buf.as-bytes (& owner)))
        [(Sha256FinalizeOk digest) (sha256.digest-bytes (& digest))]
        [(Sha256FinalizeErr _) (make-array u8 32)]))))

;; Configuration fingerprint shared by sysroot validation and extraction:
;; canonicalize to the sorted deduplicated set of active (`value != 0`) cfg
;; names so shadowing, removed zero bindings, and insertion order do not
;; cause spurious mismatches. When `stdlib-only` is true, ignore non-stdlib
;; cfg atoms that cannot affect any module under `stdlib/`.
(define (tli-hydrate-cfg-digest-with-filter
  [cfgs : sym_i64_env.SymI64Env]
  [stdlib-only : bool]) : (Array u8 32)
  (let
    [snapshot : cfg_core.CompilerCfgSnapshot
      (cfg_core.compiler-cfg-snapshot-from-env cfgs)]
    [seen-names : (__tl_dyn-array String) (__tl_make-array String snapshot.len)]
    [seen-count : i64 0]
    [active-names : (__tl_dyn-array String)
      (__tl_make-array String snapshot.len)]
    [active-values : (__tl_dyn-array i64) (__tl_make-array i64 snapshot.len)]
    [active-count : i64 0]
    (for [index (iterator.range 0 snapshot.len)]
      (let
        [name (& (array-ref snapshot.slots index))]
        [val : i64 (array-ref snapshot.values index)]
        (when
          (> (string.string-length name) 0)
          (let
            [dup? : bool false]
            (for [j (iterator.range 0 seen-count)]
              (when
                (string.eq (& (array-ref seen-names j)) name)
                (set! dup? true)))
            (unless
              dup?
              (set! (array-ref seen-names seen-count) (string.copy name))
              (+= seen-count 1)
              (when
                (and
                  (!= val 0)
                  (or (not stdlib-only) (tli-hydrate-stdlib-cfg-atom? name)))
                (set! (array-ref active-names active-count) (string.copy name))
                (set! (array-ref active-values active-count) val)
                (+= active-count 1)))))))
    (tli-hydrate-cfg-digest-from-active
      (&mut active-names)
      (&mut active-values)
      active-count)))

(define (tli-hydrate-cfg-digest [cfgs : sym_i64_env.SymI64Env]) : (Array u8 32)
  (tli-hydrate-cfg-digest-with-filter cfgs false))

(define (tli-hydrate-stdlib-cfg-digest [cfgs : sym_i64_env.SymI64Env]) : (Array
    u8
    32)
  (tli-hydrate-cfg-digest-with-filter cfgs true))

;; Compute a stdlib-scoped cfg digest directly from target + user cfg name
;; strings without touching the active intern table (used for batch cache
;; pre-warming before entry 0).
(define (tli-hydrate-stdlib-cfg-digest-for-names
  [is-windows : bool]
  [user-names : (& user-names (__tl_dyn-array String))]
  [user-count : i64]) : (Array u8 32)
  (let
    [cap : i64 (+ 4 user-count)]
    [active-names : (__tl_dyn-array String) (__tl_make-array String cap)]
    [active-values : (__tl_dyn-array i64) (__tl_make-array i64 cap)]
    [active-count : i64
      (if is-windows
        3
        4)]
    (set!
      (array-ref active-names 0)
      (if is-windows
        "windows"
        "linux"))
    (set!
      (array-ref active-names 1)
      (if is-windows
        "target-windows"
        "unix"))
    (set!
      (array-ref active-names 2)
      (if is-windows
        "os-windows"
        "target-linux"))
    (unless is-windows (set! (array-ref active-names 3) "os-linux"))
    (for [i (iterator.range 0 active-count)]
      (set! (array-ref active-values i) 1))
    (for [index (iterator.range 0 user-count)]
      (let
        [name : String (string.copy (& (array-ref user-names index)))]
        (when
          (and
            (> (string.string-length (& name)) 0)
            (tli-hydrate-stdlib-cfg-atom? (& name)))
          (let
            [dup? : bool false]
            (for [j (iterator.range 0 active-count)]
              (when
                (string.eq (& (array-ref active-names j)) (& name))
                (set! dup? true)))
            (unless
              dup?
              (set! (array-ref active-names active-count) name)
              (set! (array-ref active-values active-count) 1)
              (+= active-count 1))))))
    (tli-hydrate-cfg-digest-from-active
      (&mut active-names)
      (&mut active-values)
      active-count)))

;; Archive symbol mangling matching `compiler-backend-user-symbol-uncached`
;; without pulling backend state into the frontend/loader import graph.
;; 0: a byte kept as is; 1: a path separator; 2: a byte spelled by escape.
(define (make-tli-hydrate-symbol-byte-table) : (Array u8 256)
  (let
    [classes : (Array u8 256) (make-array u8 256)]
    (for [c (iterator.range 0 256)]
      (set!
        (array-ref classes c)
        (cond
          [(or
              (and (>= c 97) (<= c 122))
              (and (>= c 65) (<= c 90))
              (and (>= c 48) (<= c 57))
              (= c 95))
            (cast 0 : u8)]
          [(or (= c 47) (= c 92) (= c 58) (= c 46)) (cast 1 : u8)]
          [else (cast 2 : u8)])))
    classes))

;; Byte class for archive mangling: 0 safe, 1 separator, 2 escaped.
(define tli-hydrate-symbol-byte-table : (Array u8 256)
  (make-tli-hydrate-symbol-byte-table))

(define (tli-hydrate-symbol-byte-class [c : i64]) : i64
  (cast (array-ref tli-hydrate-symbol-byte-table c) : i64))

(define (tli-hydrate-symbol-byte-at [src : (Ptr u8)] [idx : i64]) : i64
  (cast
    (unsafe
      (ptr-read (ptr-offset src idx)))
    : i64))

;; `.tl` at `idx`, ending the text or followed by a separator.
(define (tli-hydrate-symbol-tl-ext-at? [src : (Ptr u8)] [n : i64] [idx : i64]) : bool
  (let
    [after : i64 (+ idx 3)]
    (and
      (<= after n)
      (= (tli-hydrate-symbol-byte-at src idx) 46)
      (= (tli-hydrate-symbol-byte-at src (+ idx 1)) 116)
      (= (tli-hydrate-symbol-byte-at src (+ idx 2)) 108)
      (or
        (= after n)
        (=
          (tli-hydrate-symbol-byte-class (tli-hydrate-symbol-byte-at src after))
          1)))))

;; The fixed spelling of an unsafe symbol byte; "" means `_u` plus two
;; lowercase hex digits.
(define (tli-hydrate-symbol-escape [c : char]) : String
  (cond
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
    [else ""]))

(define (tli-hydrate-hex-digit-byte [n : i64]) : u8
  (cast
    (if (< n 10)
      (+ n 48)
      (+ n 87))
    : u8))

;; Copies `text[start..start+len)` to `dst` at `at` when `write?`; returns the
;; next output offset.
(define (tli-hydrate-symbol-put-range!
  [dst : (MutPtr u8)]
  [write? : bool]
  [at : i64]
  [text : (& text str)]
  [start : i64]
  [len : i64]) : i64
  (when
    (and write? (> len 0))
    (unsafe
      (string.str-copy-bytes-into
        (ptr-offset (string-data text) start)
        dst
        at
        len)))
  (+ at len))

(define (tli-hydrate-symbol-put-byte!
  [dst : (MutPtr u8)]
  [write? : bool]
  [at : i64]
  [byte : u8]) : i64
  (when
    write?
    (unsafe
      (ptr-write! (ptr-offset dst at) byte)))
  (+ at 1))

;; The archive spelling of `name` after the `_tl_` prefix, written to `dst`
;; when `write?`. Returns its byte length either way, so one counting pass
;; sizes the single allocation the writing pass fills.
(define (tli-hydrate-archive-symbol-body!
  [name : (& name str)]
  [dst : (MutPtr u8)]
  [write? : bool]) : i64
  (let
    [src : (Ptr u8)
      (unsafe
        (string-data name))]
    [i : i64 0]
    [n : i64 (string.string-length name)]
    [run-start : i64 0]
    [out : i64 0]
    [emitted : bool false]
    [pending-separator : bool false]
    (while (< i n)
      (let
        [c : i64 (tli-hydrate-symbol-byte-at src i)]
        [class : i64 (tli-hydrate-symbol-byte-class c)]
        (cond
          [(and (= c 46) (tli-hydrate-symbol-tl-ext-at? src n i))
            (when
              (> i run-start)
              (set!
                out
                (tli-hydrate-symbol-put-range!
                  dst
                  write?
                  out
                  name
                  run-start
                  (- i run-start)))
              (set! emitted true))
            (+= i 3)
            (set! run-start i)]
          [(= class 1)
            (when
              (> i run-start)
              (set!
                out
                (tli-hydrate-symbol-put-range!
                  dst
                  write?
                  out
                  name
                  run-start
                  (- i run-start)))
              (set! emitted true))
            (when emitted (set! pending-separator true))
            (+= i 1)
            (set! run-start i)]
          [(= class 0)
            (when
              (and pending-separator (= i run-start))
              (set!
                out
                (tli-hydrate-symbol-put-byte! dst write? out (cast 95 : u8)))
              (set! pending-separator false))
            (+= i 1)
            ;; The rest of a safe run changes no state; copy it with the run.
            (unsafe
              (let
                [classes : (Ptr u8)
                  (ptr-cast
                    (__tl_array-data tli-hydrate-symbol-byte-table)
                    : (Ptr u8))]
                (while (and
                  (< i n)
                  (=
                    (ptr-read
                      (ptr-offset
                        classes
                        (cast (ptr-read (ptr-offset src i)) : i64)))
                    (cast 0 : u8)))
                  (+= i 1))))]
          [else
            (when
              (> i run-start)
              (set!
                out
                (tli-hydrate-symbol-put-range!
                  dst
                  write?
                  out
                  name
                  run-start
                  (- i run-start))))
            (when
              pending-separator
              (set!
                out
                (tli-hydrate-symbol-put-byte! dst write? out (cast 95 : u8)))
              (set! pending-separator false))
            (let
              [escape : String (tli-hydrate-symbol-escape (cast c : char))]
              [escape-len : i64 (string.string-length (& escape))]
              (if (> escape-len 0)
                (set!
                  out
                  (tli-hydrate-symbol-put-range!
                    dst
                    write?
                    out
                    (& escape)
                    0
                    escape-len))
                (let
                  [code : i64 c]
                  (set!
                    out
                    (tli-hydrate-symbol-put-byte! dst write? out (cast 95 : u8)))
                  (set!
                    out
                    (tli-hydrate-symbol-put-byte!
                      dst
                      write?
                      out
                      (cast 117 : u8)))
                  (set!
                    out
                    (tli-hydrate-symbol-put-byte!
                      dst
                      write?
                      out
                      (tli-hydrate-hex-digit-byte (/ code 16))))
                  (set!
                    out
                    (tli-hydrate-symbol-put-byte!
                      dst
                      write?
                      out
                      (tli-hydrate-hex-digit-byte (% code 16)))))))
            (set! emitted true)
            (+= i 1)
            (set! run-start i)])))
    (tli-hydrate-symbol-put-range!
      dst
      write?
      out
      name
      run-start
      (- n run-start))))

;; The output of one input byte is at most ten bytes (a joined separator and
;; `_question`), so a name up to this many bytes mangles in a single pass.
(define tli-hydrate-archive-symbol-scratch-name-bytes : i64
  102)

(define (tli-hydrate-archive-user-symbol [name : (& name str)]) : String
  (if (string.eq name "main")
    "main"
    (let
      [n : i64 (string.string-length name)]
      [scratch : (Array u8 1024) (make-array u8 1024)]
      [scratch-ptr : (MutPtr u8)
        (unsafe
          (ptr-cast (ptr-addr-of scratch) : (MutPtr u8)))]
      [one-pass? : bool (<= n tli-hydrate-archive-symbol-scratch-name-bytes)]
      [body-len : i64
        (tli-hydrate-archive-symbol-body! name scratch-ptr one-pass?)]
      [len : i64 (+ body-len 4)]
      [dst : (MutPtr u8) (string.string-runtime-alloc len)]
      (unsafe
        (ptr-write! dst (cast 95 : u8)))
      (unsafe
        (ptr-write! (ptr-offset dst 1) (cast 116 : u8)))
      (unsafe
        (ptr-write! (ptr-offset dst 2) (cast 108 : u8)))
      (unsafe
        (ptr-write! (ptr-offset dst 3) (cast 95 : u8)))
      (if one-pass?
        (when
          (> body-len 0)
          (unsafe
            (string.str-copy-bytes-into
              (ptr-cast scratch-ptr : (Ptr u8))
              dst
              4
              body-len)))
        (begin
          (tli-hydrate-archive-symbol-body!
            name
            (unsafe
              (ptr-offset dst 4))
            true)
          unit))
      (unsafe
        (string-from-bytes (ptr-cast dst : (Ptr u8)) len)))))

(define (tli-hydrate-symbol-leaf [name : (& name str)]) : String
  (let
    [n : i64 (string.string-length name)]
    [slash : i64 (- n 1)]
    (while (and (>= slash 0) (not (= (string.string-ref name slash) '/')))
      (-= slash 1))
    (if (< slash 0)
      (string.copy name)
      (string.substring name (+ slash 1) (- n (+ slash 1))))))

(define (tli-hydrate-runtime-prelude-helper-symbol
  [module-name : (& str)]
  [leaf : (& str)]) : String
  (if (not (string.eq module-name "stdlib.runtime"))
    ""
    (cond
      [(string.eq leaf "int-to-string") "tl_int_to_string"]
      [(string.eq leaf "substring") "tl_substring"]
      [(string.eq leaf "str-view") "tl_str_view"]
      [(string.eq leaf "string-concat") "tl_string_concat"]
      [(string.eq leaf "string-concat3") "tl_string_concat3"]
      [(string.eq leaf "string-concat4") "tl_string_concat4"]
      [(string.eq leaf "string-concat5") "tl_string_concat5"]
      [(string.eq leaf "atomic-i64-load-ptr") "tl_atomic_i64_load_ptr"]
      [(string.eq leaf "atomic-i64-store-ptr!") "tl_atomic_i64_store_ptr"]
      [(string.eq leaf "atomic-i64-add-ptr!") "tl_atomic_i64_add_ptr"]
      [(string.eq leaf "atomic-i64-fetch-add-ptr!")
        "tl_atomic_i64_fetch_add_ptr"]
      [(string.eq leaf "atomic-i64-cas-ptr!") "tl_atomic_i64_cas_ptr"]
      [(string.eq leaf "atomic-i32-load-ptr") "tl_atomic_i32_load_ptr"]
      [(string.eq leaf "atomic-i32-store-ptr!") "tl_atomic_i32_store_ptr"]
      [(string.eq leaf "atomic-i32-add-ptr!") "tl_atomic_i32_add_ptr"]
      [(string.eq leaf "atomic-i32-fetch-add-ptr!")
        "tl_atomic_i32_fetch_add_ptr"]
      [(string.eq leaf "atomic-i32-cas-ptr!") "tl_atomic_i32_cas_ptr"]
      [else ""])))

(define (tli-hydrate-archive-qualified-symbol
  [source-path : (& str)]
  [module-name : (& str)]
  [link-symbol : (& str)]) : String
  (cond
    [(> (string.string-length source-path) 0)
      (let
        [qualified : String
          (string.concat3-borrowed source-path "::" link-symbol)]
        (tli-hydrate-archive-user-symbol (& qualified)))]
    [(> (string.string-length module-name) 0)
      (let
        [qualified : String
          (string.concat3-borrowed module-name "/" link-symbol)]
        (tli-hydrate-archive-user-symbol (& qualified)))]
    [else (tli-hydrate-archive-user-symbol link-symbol)]))

(define (tli-hydrate-archive-fn-symbol-with-mode
  [is-stdlib : bool]
  [source-path : (& str)]
  [row : (& tli.TliFnDecl)]) : String
  (cond
    [row.is-extern (string.copy (& row.link-symbol))]
    [(and
        (= row.meta-kind 1)
        (> (string.string-length (& row.export-symbol)) 0))
      (cabi.compiler-abi-c-export-body-symbol
        (string.copy (& row.export-symbol)))]
    [(not is-stdlib) (string.copy (& row.link-symbol))]
    [else
      (let
        [rt-sym : String
          (tli-hydrate-runtime-prelude-helper-symbol
            (& row.module-name)
            (& row.name))]
        (if (> (string.string-length (& rt-sym)) 0)
          rt-sym
          (tli-hydrate-archive-qualified-symbol
            source-path
            (& row.module-name)
            (& row.link-symbol))))]))

(define (tli-hydrate-archive-dispatch-symbol-with-mode
  [is-stdlib : bool]
  [source-path : (& str)]
  [row : (& tli.TliDispatchDecl)]) : String
  (if is-stdlib
    (tli-hydrate-archive-qualified-symbol
      source-path
      (& row.module-name)
      (& row.link-symbol))
    (string.copy (& row.link-symbol))))

(define (tli-hydrate-archive-value-symbol-with-mode
  [is-stdlib : bool]
  [source-path : (& str)]
  [row : (& tli.TliValueDecl)]) : String
  (if (or row.is-extern (not is-stdlib))
    (string.copy (& row.link-symbol))
    (tli-hydrate-archive-qualified-symbol
      source-path
      (& row.module-name)
      (& row.link-symbol))))

;; Compact sidecar facts projected alongside body-less interface ASTs.
(defstruct TliHydratedGlobalWrite
  (symbol-id i64)
  (flags u8))

(defstruct TliHydratedFnSummaryRow
  (effect-flags i64)
  (arena-arg-store-mask i64)
  (arena-arg-store-extra (__tl_dyn-array i64))
  ;; The facts' `arena-call-sets` slot of the summary's call set, else -1.
  (arena-call-set i64)
  (global-writes (__tl_dyn-array TliHydratedGlobalWrite))
  ;; The globals a spawned-task check sees the function write and read.
  (spawn-writes (__tl_dyn-array TliHydratedGlobalWrite))
  (spawn-reads (__tl_dyn-array TliHydratedGlobalWrite))
  ;; The facts' `arena-call-sets` slot of the summary's spawn call set, else -1.
  (spawn-call-set i64)
  (link-symbol-id i64)
  (call-memory i64)
  (call-clean u8)
  (return-alias i64)
  (inline-ir-offset i64)
  (inline-ir-len i64)
  (inline-ir-sha256 (Array u8 32))
  (is-extern bool)
  (program-shadowed bool)
  (record-index i64)
  (fn-index i64))

(defstruct TliHydratedSpmdInline
  (params ast.AstParamList)
  (ret ast.AstType)
  (body-id i64))

(defstruct TliHydratedMacroEntry
  (identity-id i64)
  (flags i64)
  (result-kind u8)
  (tlci-entry-index i64)
  (tlci-catalog-sha256 (Array u8 32))
  ;; The interpreted fallback re-reads the defining source: only the module,
  ;; source path, digest and cfgs this interface was produced from select its body.
  (module-id i64)
  (source-path-id i64)
  (source-sha256 (Array u8 32))
  (source-cfg-names (__tl_dyn-array String))
  ;; Cached fallback AST body ids for the active pool context (avoids
  ;; re-parsing the declaring source on repeated expansions of macros from
  ;; the same file).
  (fallback-pool-bases i64)
  (fallback-body-id i64)
  (fallback-replaying bool))

(defstruct TliHydratedTypeLayout
  (is-struct bool)
  (size i64)
  (align i64)
  (field-names (__tl_dyn-array i64))
  (field-offsets (__tl_dyn-array i64)))

(import (vector.vector TliHydratedFnSummaryRow core) as fn_summary_vec)
(import (vector.vector TliHydratedSpmdInline core) as spmd_inline_vec)
(import (vector.vector TliHydratedMacroEntry core) as macro_vec)
(import (vector.vector TliHydratedTypeLayout core) as layout_vec)
(import (vector.vector (__tl_dyn-array i64) core) as archive_symbols_vec)
(import (vector.vector tli.TliType core) as call_type_vec)

;; Catalog coordinates only. Nothing here borrows the loader's AST or its
;; pools. The summary owns the record/function pair and the archive symbol.
(defstruct TliDeferredFn
  (slot i64)
  (owner i64)
  (provenance i64)
  (name i64)
  (before i64))

(import (vector.vector TliDeferredFn core) as deferred_vec)

(defstruct TliHydratedFacts
  (projection-root i64)
  (deferred deferred_vec.Vec)
  (demand tli_i64_map.Map)
  (owner-arena i64)
  (catalog-ptr i64)
  (emitted (__tl_dyn-array bool))
  (hydrated-module-count i64)
  (any-fn-program-shadow bool)
  ;; Module id -> the provenance id of the rows its interface projected.
  (hydrated-modules tli_i64_map.Map)
  (fn-summary-slots tli_i64_map.Map)
  (fn-summary-by-link-slots tli_i64_map.Map)
  (fn-summaries fn_summary_vec.Vec)
  ;; In projection order, matching the multi-catalog's startup order.
  ;; Each array stores function, value, and dispatch archive IDs in row order.
  (archive-symbols archive_symbols_vec.Vec)
  (spmd-inline-slots tli_i64_map.Map)
  (spmd-inline-entries spmd_inline_vec.Vec)
  (macro-slots tli_i64_map.Map)
  (macros macro_vec.Vec)
  (cleanup-link-symbols tli_i64_map.Map)
  (type-layout-slots tli_i64_map.Map)
  (type-layouts layout_vec.Vec)
  ;; Every projected record's `arena-call-types`, and its `arena-call-sets`
  ;; with indices into them. A checker hydrates the types where it reads them:
  ;; type ids belong to the type pool installed at that point.
  (arena-call-types call_type_vec.Vec)
  (arena-call-sets archive_symbols_vec.Vec)
  ;; The `arena-call-sets` slot of row 0 of the record being projected.
  (arena-call-set-base i64)
  ;; The `global-write-sets` of the record being projected, each symbol
  ;; interned once.
  (record-write-sets (__tl_dyn-array (__tl_dyn-array TliHydratedGlobalWrite))))

(define (tli-hydrated-facts-new [module-count : i64]) : TliHydratedFacts
  (TliHydratedFacts
    -1
    (deferred_vec.new)
    (tli_i64_map.with-capacity 8)
    (arena.tl_arena_current)
    0
    (__tl_make-array bool module-count)
    0
    false
    (tli_i64_map.with-capacity 32)
    (tli_i64_map.with-capacity 256)
    (tli_i64_map.with-capacity 256)
    (fn_summary_vec.new)
    (archive_symbols_vec.new)
    (tli_i64_map.with-capacity 8)
    (spmd_inline_vec.new)
    (tli_i64_map.with-capacity 64)
    (macro_vec.new)
    (tli_i64_map.with-capacity 4)
    (tli_i64_map.with-capacity 128)
    (layout_vec.new)
    (call_type_vec.new)
    (archive_symbols_vec.new)
    0
    (__tl_make-array (__tl_dyn-array TliHydratedGlobalWrite) 0)))

(define (tli-hydrated-facts-fn-summary-slot-by-link
  [facts : (& TliHydratedFacts)]
  [link-symbol-id : i64]) : i64
  (tli_i64_map.get-value-or
    (& facts.fn-summary-by-link-slots)
    link-symbol-id
    -1))

(define (tli-hydrated-cleanup-link-symbol
  [facts : (& TliHydratedFacts)]
  [nominal-id : i64]) : i64
  (tli_i64_map.get-value-or (& facts.cleanup-link-symbols) nominal-id -1))

(define (tli-hydrated-facts-module-provenance-id
  [facts : (& TliHydratedFacts)]
  [module-id : i64]) : i64
  (tli_i64_map.get-value-or (& facts.hydrated-modules) module-id -1))

(define (tli-hydrated-facts-fn-summary-slot
  [facts : (& TliHydratedFacts)]
  [symbol-id : i64]) : i64
  (tli_i64_map.get-value-or (& facts.fn-summary-slots) symbol-id -1))

(define (tli-hydrated-facts-fn-summary-at
  [facts : (& facts TliHydratedFacts)]
  [slot : i64]) : (& facts TliHydratedFnSummaryRow)
  (& (array-ref facts.fn-summaries.slots slot)))

(define (tli-hydrated-facts-arena-call-set
  [facts : (& facts TliHydratedFacts)]
  [slot : i64]) : (& facts (__tl_dyn-array i64))
  (& (array-ref facts.arena-call-sets.slots slot)))

(define (tli-hydrated-facts-arena-call-type
  [facts : (& facts TliHydratedFacts)]
  [index : i64]) : (& facts tli.TliType)
  (& (array-ref facts.arena-call-types.slots index)))

(define (tli-hydrated-fn-summary-arena-arg-store?
  [row : (& TliHydratedFnSummaryRow)]
  [index : i64]) : bool
  (cond
    [(< index 0) false]
    [(< index 64) (!= 0 (bit-and row.arena-arg-store-mask (shl 1 index)))]
    [else
      (for [slot (iterator.range 0 (array-length row.arena-arg-store-extra))]
        (when
          (= (array-ref row.arena-arg-store-extra slot) index)
          (return true)))
      false]))

(define (tli-hydrated-facts-macro-slot
  [facts : (& TliHydratedFacts)]
  [identity-id : i64]) : i64
  (tli_i64_map.get-value-or (& facts.macro-slots) identity-id -1))

(define (tli-hydrated-facts-macro-at
  [facts : (& facts TliHydratedFacts)]
  [slot : i64]) : (& facts TliHydratedMacroEntry)
  (& (array-ref facts.macros.slots slot)))

(define (tli-hydrated-facts-macro-uses-expr-type?
  [facts : (& TliHydratedFacts)]
  [identity-id : i64]) : bool
  (let
    [slot : i64 (tli-hydrated-facts-macro-slot facts identity-id)]
    (if (< slot 0)
      false
      (!=
        0
        (bit-and
          (tli-hydrated-facts-macro-at facts slot).flags
          tli.tli-macro-uses-expr-type)))))

(define (tli-hydrated-facts-macro-cached-fallback-body-id
  [facts : (& TliHydratedFacts)]
  [slot : i64]
  [pool-bases : i64]) : i64
  (if (and
    (= (tli-hydrated-facts-macro-at facts slot).fallback-pool-bases pool-bases)
    (>= (tli-hydrated-facts-macro-at facts slot).fallback-body-id 0))
    (tli-hydrated-facts-macro-at facts slot).fallback-body-id
    -1))

(define (tli-hydrated-facts-macro-cache-fallback!
  [facts : (&mut TliHydratedFacts)]
  [slot : i64]
  [pool-bases : i64]
  [body-id : i64]) : unit
  (set! (array-ref facts.macros.slots slot).fallback-pool-bases pool-bases)
  (set! (array-ref facts.macros.slots slot).fallback-body-id body-id))

;; What the interpreted fallback needs to re-read a hydrated macro's body.
(defstruct TliHydratedMacroSource
  (module-id i64)
  (source-path-id i64)
  (source-sha256 (Array u8 32))
  (source-cfg-names (__tl_dyn-array String)))

(define (tli-hydrated-facts-macro-fallback-replaying?
  [facts : (& TliHydratedFacts)]
  [slot : i64]) : bool
  (array-ref facts.macros.slots slot).fallback-replaying)

(define (tli-hydrated-facts-macro-set-fallback-replaying!
  [facts : (&mut TliHydratedFacts)]
  [slot : i64]
  [replaying : bool]) : unit
  (set! (array-ref facts.macros.slots slot).fallback-replaying replaying))

(define (tli-hydrated-facts-macro-source
  [facts : (& TliHydratedFacts)]
  [slot : i64]) : TliHydratedMacroSource
  (let
    [digest : (Array u8 32) (make-array u8 32)]
    (for [index (iterator.range 0 32)]
      (set!
        (array-ref digest index)
        (array-ref (tli-hydrated-facts-macro-at facts slot).source-sha256 index)))
    (TliHydratedMacroSource
      (tli-hydrated-facts-macro-at facts slot).module-id
      (tli-hydrated-facts-macro-at facts slot).source-path-id
      digest
      (tli-hydrate-string-array-copy
        (& (array-ref facts.macros.slots slot).source-cfg-names)))))

;; The fallback may read a body only from the exact source text the interface
;; was produced from.
(define (tli-hydrated-macro-source-matches?
  [source : (& TliHydratedMacroSource)]
  [text : (& str)]) : bool
  (match (sha256.digest (byte_buf.str-as-bytes text))
    [(Sha256FinalizeOk digest)
      (let
        [actual : (Array u8 32) (sha256.digest-bytes (& digest))]
        (codec.tli-digest-eq? (& actual) (& source.source-sha256)))]
    [_ false]))

;; The text to re-read a hydrated macro body from. The stdlib sysroot builder
;; parses and hashes each `<tli-stdlib>:` module as this compiler's embedded
;; payload projection (inline tests blanked), not as a checkout file (#10590),
;; so that projection is the body when its digest is the recorded one. Every
;; other case keeps the caller's disk read, which must still match.
(define (tli-hydrated-macro-source-text
  [source : (& TliHydratedMacroSource)]
  [provenance : (& str)]
  [disk : io.ResultIoString]) : io.ResultIoString
  (let
    [prefix : String "<tli-stdlib>:stdlib/"]
    [plen : i64 (string.string-length (& prefix))]
    [len : i64 (string.string-length provenance)]
    (unless
      (tli-hydrate-string-starts-with? provenance (& prefix))
      (return disk))
    (match (ces.compiler-embedded-stdlib-lookup
      (string.substring provenance plen (- len plen)))
      [(CompilerEmbeddedStdlibSomeSource text)
        (if (tli-hydrated-macro-source-matches? source (& text))
          (OkIoString text)
          disk)]
      [(CompilerEmbeddedStdlibNoSource) disk])))

(define (tli-hydrated-macro-validate
  [entry : (& TliHydratedMacroEntry)]
  [actual-entry : i64]
  [catalog-digest : (& (Array u8 32))]) : TliNativeMacro
  (if (and
    (!= 0 (bit-and entry.flags 1))
    (= 0 (bit-and entry.flags 2))
    (>= actual-entry 0)
    (= actual-entry entry.tlci-entry-index)
    (codec.tli-digest-eq? (& entry.tlci-catalog-sha256) catalog-digest))
    (Native entry.identity-id actual-entry entry.result-kind)
    Unavailable))

(define (tli-hydrated-facts-type-layout-slot
  [facts : (& TliHydratedFacts)]
  [nominal-id : i64]) : i64
  (tli_i64_map.get-value-or (& facts.type-layout-slots) nominal-id -1))

(define (tli-hydrate-decl-meta [comptime-only : bool] [markers : i64]) : ast.AstDeclMeta
  (if comptime-only
    (ast.AstDeclMeta (box (ast.AstDeclMetaValue.Comptime No markers)))
    (ast.ast-decl-meta-runtime-with-aggregate-markers markers)))

(define (tli-hydrate-wrap-unsafe [unsafe-decl : bool] [decl : ast.AstDecl]) : ast.AstDecl
  (if unsafe-decl
    (ast.AstDecl.Unsafe (box decl))
    decl))

(define (tli-hydrate-link-inputs
  [items : (& items (__tl_dyn-array tli.TliExternLinkInput))]) : ast.AstExternLinkInputList
  (let
    [count : i64 (array-length items)]
    [slots : (__tl_dyn-array ast.AstExternLinkInput)
      (__tl_make-array ast.AstExternLinkInput count)]
    (for [index (iterator.range 0 count)]
      (let
        [row (& (array-ref items index))]
        (set!
          (array-ref slots index)
          (match row.kind
            [0 (ast.AstExternLinkInput.Lib (string.copy (& row.name)))]
            [1 (ast.AstExternLinkInput.Search (string.copy (& row.name)))]
            [_ (ast.AstExternLinkInput.Arg (string.copy (& row.name)))]))))
    (ast.AstExternLinkInputList slots count)))

(define (tli-hydrate-const-expr
  [pools : ast.AstNodePoolContext]
  [value : (& tli.TliConst)]
  [ty : (& tli.TliType)]) : i64
  (let
    [node : ast.AstExpr
      (match value
        [(I64 n) (ast.AstExpr.Literal (ast.ast-lit-int n))]
        [(U64 n)
          (match ty
            [(Char) (ast.AstExpr.Literal (ast.AstLiteral.Char (cast n : char)))]
            [_ (ast.AstExpr.Literal (ast.ast-lit-int n))])]
        [(F64Bits bits)
          (ast.AstExpr.Literal
            (ast.AstLiteral.Float
              (cfloat.compiler-float-format-f64
                (math.f64-from-bits (cast bits : u64)))))]
        [(Bool b) (ast.AstExpr.Literal (ast.AstLiteral.Bool b))]
        [(String s)
          (ast.AstExpr.Literal (ast.ast-lit-generated-string (string.copy s)))]
        [(Bytes raw)
          (let
            [n : i64 (array-length raw)]
            [copy : (__tl_dyn-array u8) (__tl_make-array u8 n)]
            (for [i (iterator.range 0 n)]
              (set! (array-ref copy i) (array-ref raw i)))
            (ast.AstExpr.BinaryData
              (byte_buf.to-string (byte_buf.from-array copy))))]
        [_ (ast.AstExpr.Literal (ast.AstLiteral.Unit))])]
    (ast.ast-node-pool-context-expr-push pools node)))

(define (tli-hydrate-push-decl!
  [decls : (&mut ast.AstDeclList)]
  [paths : (&mut ast.AstDeclPathList)]
  [modules : (&mut ast.AstDeclModuleList)]
  [decl : ast.AstDecl]
  [source-path : (& str)]
  [owner-id : i64]
  [provenance-id : i64]) : unit
  (ast.ast-decl-list-push decls decl)
  (ast.ast-decl-path-list-push-with-owner-and-provenance-id
    paths
    (string.copy source-path)
    owner-id
    provenance-id)
  (ast.ast-decl-module-list-push-id modules owner-id))

(define (tli-template-surface-key
  [row : (& row tli.TliModuleRecord)]
  [package-name : (& str)]
  [build : (& str)])
  (:cold) : surface_identity.SurfaceIdentityKey
  (let
    [owner : String
      (if (> (string.string-length package-name) 0)
        (string.copy package-name)
        ;; An explicitly loaded interface has no manifest registration.
        (let
          [end : i64
            (string.index-of-byte (& row.source-path) 0 (cast 47 : u8))]
          (if (> end 0)
            (string.substring (& row.source-path) 0 end)
            "")))]
    (surface_identity.SurfaceIdentityKey
      owner
      (__tl_make-array (string.copy (& row.name)))
      (sha256.to-hex (& (sha256.Sha256Digest row.source-sha256)))
      (string.copy build)
      (sha256.to-hex (& (sha256.Sha256Digest row.cfg-fingerprint-sha256))))))

(define (tli-template-structural-session)
  (:cold) : intern_state.InternStructuralSessionHandle
  (let
    [interns : intern.InternCompatState
      (intern.intern-compat-state-capture-active)]
    (intern_state.intern-structural-session-handle-from-source-names
      (intern.intern-source-name-session-handle-from-state (& interns)))))

(define (tli-template-decl? [decl : (& ast.AstDecl)]) : bool
  (match (ast.ast-decl-unwrapped decl)
    [(DefFn _ _ params _ _ _)
      (any? [index (iterator.range 0 params.len)]
        (match (ast.ast-param-list-get
          (& params)
          index
          (ast.ast-param-fallback))
          [(Param _ _ comptime?) comptime?]))]
    [_ false]))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (defenum TliTemplateEncodeResult
    (Ok tli.TliTemplatePayload)
    (Err String)))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (tli-template-encode
    [row : (& row tli.TliModuleRecord)]
    [package-name : (& str)]
    [build : (& str)]
    [decls : (& ast.AstDeclList)]
    [pools : ast.AstNodePoolContext])
    (:cold) : TliTemplateEncodeResult
    (let
      [module-id : i64 (tli-hydrate-name (& row.name))]
      [path-id : i64 (tli-hydrate-name (& row.source-path))]
      [paths : ast.AstDeclPathList (ast.ast-decl-path-list-new)]
      [modules : ast.AstDeclModuleList (ast.ast-decl-module-list-new)]
      (for [index (iterator.range 0 (ast.ast-decl-list-len decls))]
        (unless
          (tli-template-decl? (ast.ast-decl-list-ref-borrowed decls index))
          (return (Err "TLI template payload contains a runtime declaration")))
        (ast.ast-decl-path-list-push-with-owner-and-provenance-id
          (&mut paths)
          (string.copy (& row.source-path))
          module-id
          path-id)
        (ast.ast-decl-module-list-push-id (&mut modules) module-id))
      (match (surface_ast.surface-ast-encode-selected
        (tli-template-surface-key row package-name build)
        (tli-template-structural-session)
        decls
        (& paths)
        (& modules)
        pools)
        [(Err message) (Err message)]
        [(Ok identity-bytes ast-bytes)
          (if (or
            (> (array-length identity-bytes) codec.tli-max-count)
            (> (array-length ast-bytes) codec.tli-max-count))
            (Err "TLI template payload exceeds the blob size limit")
            (Ok (tli.TliTemplatePayload identity-bytes ast-bytes)))]))))

(defenum TliTemplateDecodeResult
  (Ok ast.AstDeclList)
  (Err tli.TliDecodeError String))

(defstruct TliTemplateGraphBounds
  (expr-limit i64)
  (type-limit i64)
  (type-bases i64)
  (valid bool))

(define (tli-template-check-expr-id!
  [bounds : (&mut bounds TliTemplateGraphBounds)]
  [id : i64])
  (:cold) : unit
  (when (or (< id 0) (>= id bounds.expr-limit)) (set! bounds.valid false)))

(define (tli-template-check-type-id!
  [bounds : (&mut bounds TliTemplateGraphBounds)]
  [id : i64])
  (:cold) : unit
  (when (or (< id 0) (>= id bounds.type-limit)) (set! bounds.valid false)))

(define (tli-template-check-type!
  [bounds : (&mut TliTemplateGraphBounds)]
  [ty : ast.AstType])
  (:cold) : unit
  (ast.ast-type-for-each-child
    ty
    (deref bounds).type-bases
    tli-template-check-type-id!
    bounds))

(define (tli-template-check-pattern!
  [bounds : (&mut TliTemplateGraphBounds)]
  [pattern : ast.AstPattern])
  (:cold) : unit
  (match pattern
    [(Var _ (Some ty)) (tli-template-check-type! bounds ty)]
    [(or (Tuple items) (Array items) (Slice items _) (Or items)
         (Variant _ items) (Fields items) (Field _ items))
      (let
        [patterns : ast.AstPatternList (deref items)]
        (for [index (iterator.range 0 (ast.ast-pattern-list-len (& patterns)))]
          (tli-template-check-pattern!
            bounds
            (ast.ast-pattern-list-get
              (& patterns)
              index
              (ast.ast-pattern-fallback)))))]
    [_ unit]))

;; The surface writer compacts children before parents. Validate this order
;; before passing IDs to the AST remapper, whose input is a producer-owned DAG.
(define (tli-template-graph-valid?
  [pools : ast.AstNodePoolContext]
  [decls : (& ast.AstDeclList)])
  (:cold) : bool
  (let
    [bounds : TliTemplateGraphBounds
      (TliTemplateGraphBounds
        0
        0
        (ast.ast-node-pool-context-type-segment-bases (& pools))
        true)]
    [children : ast.AstExprChildList (ast.ast-expr-child-list-with-capacity 0)]
    [types : i64 (ast.ast-node-pool-context-type-len pools)]
    [exprs : i64 (ast.ast-node-pool-context-expr-len pools)]
    (for [index (iterator.range 0 types)]
      (set! bounds.type-limit index)
      (tli-template-check-type!
        (&mut bounds)
        (ast.ast-node-pool-context-type-get pools index)))
    (set! bounds.type-limit types)
    (for [index (iterator.range 0 exprs)]
      (set! bounds.expr-limit index)
      (ast.ast-expr-child-list-truncate! (&mut children) 0)
      (ast.ast-expr-children-into!
        (ast.ast-node-pool-context-expr-get pools index)
        (&mut children))
      (for [child (iterator.range 0 children.len)]
        (match (ast.ast-expr-child-list-get
          (& children)
          child
          (ast.ast-expr-child-fallback))
          [(Expr id) (tli-template-check-expr-id! (&mut bounds) id)]
          [(TypeId id) (tli-template-check-type-id! (&mut bounds) id)]
          [(Type ty) (tli-template-check-type! (&mut bounds) ty)]
          [(Pattern pattern)
            (tli-template-check-pattern! (&mut bounds) pattern)])))
    (set! bounds.expr-limit exprs)
    (for [index (iterator.range 0 (ast.ast-decl-list-len decls))]
      (let
        [decl : ast.AstDecl (ast.ast-decl-list-ref decls index)]
        (match (ast.ast-decl-unwrapped (& decl))
          [(DefFn _ _ params ret body _)
            (tli-template-check-expr-id! (&mut bounds) body)
            (tli-template-check-type! (&mut bounds) ret)
            (for [param-index (iterator.range 0 params.len)]
              (match (ast.ast-param-list-get
                (& params)
                param-index
                (ast.ast-param-fallback))
                [(Param _ ty _) (tli-template-check-type! (&mut bounds) ty)]))]
          [_ (set! bounds.valid false)])
        (match (ast.ast-decl-generated-meta (& decl))
          [(Some _ _ args _)
            (for [arg-index (iterator.range 0 args.len)]
              (tli-template-check-expr-id!
                (&mut bounds)
                (ast.ast-expr-list-get (& args) arg-index -1)))]
          [(No) unit])))
    bounds.valid))

(define (tli-template-decode-into
  [row : (& row tli.TliModuleRecord)]
  [key : (& surface_identity.SurfaceIdentityKey)]
  [source-pools : ast.AstNodePoolContext]
  [pools : ast.AstNodePoolContext])
  (:cold) : TliTemplateDecodeResult
  (match (surface_identity.surface-identity-hydrate
    (& row.templates.identity)
    key)
    [(or (Err message) (KeyMismatch message))
      (Err tli.TliDecodeError.UnknownTag message)]
    [(Ok identity)
      (match (surface_ast.surface-ast-decode
        (& row.templates.ast)
        (tli-template-structural-session)
        (& identity.remap)
        source-pools)
        [(Err message) (Err tli.TliDecodeError.UnknownTag message)]
        [(Limit message) (Err tli.TliDecodeError.Limit message)]
        [(Ok decoded)
          (let
            [module-id : i64 (tli-hydrate-name (& row.name))]
            [path-id : i64 (tli-hydrate-name (& row.source-path))]
            [count : i64 (ast.ast-decl-list-len (& decoded.decls))]
            (when
              (= count 0)
              (return
                (Err
                  tli.TliDecodeError.UnknownTag
                  "TLI template surface is empty")))
            (for [index (iterator.range 0 count)]
              (unless
                (and
                  (=
                    (ast.ast-decl-path-list-owner-id (& decoded.paths) index -1)
                    module-id)
                  (=
                    (ast.ast-decl-path-list-provenance-id
                      (& decoded.paths)
                      index
                      -1)
                    path-id)
                  (=
                    (ast.ast-decl-module-list-get-id
                      (& decoded.modules)
                      index
                      -1)
                    module-id)
                  (string.eq
                    (ast.ast-decl-path-list-get (& decoded.paths) index "")
                    (& row.source-path))
                  (tli-template-decl?
                    (ast.ast-decl-list-ref-borrowed (& decoded.decls) index)))
                (return
                  (Err
                    tli.TliDecodeError.UnknownTag
                    "TLI template declaration disagrees with its module record"))))
            (unless
              (tli-template-graph-valid? source-pools (& decoded.decls))
              (return
                (Err
                  tli.TliDecodeError.UnknownTag
                  "TLI template references an invalid AST node")))
            (match (ast.ast-program-copy-append-with-pools
              source-pools
              pools
              (& (ast.ast-program decoded.decls)))
              [(AstProgramCompaction program _)
                (match program
                  [(Program decls) (Ok (deref decls))])]))])]))

(define (tli-template-decode
  [row : (& row tli.TliModuleRecord)]
  [package-name : (& str)]
  [build : (& str)]
  [pools : ast.AstNodePoolContext])
  (:cold) : TliTemplateDecodeResult
  (let
    [scratch : arena.Arena (arena.make)]
    [source-pools : ast.AstNodePoolContext
      (ast.ast-node-pool-context-new-with-capacities-in-arena
        0
        0
        (arena.raw-handle scratch))]
    [decoded : TliTemplateDecodeResult
      (tli-template-decode-into
        row
        (& (tli-template-surface-key row package-name build))
        source-pools
        pools)]
    (ast.ast-node-pool-context-destroy-storage! source-pools)
    (arena.destroy-safe! scratch)
    decoded))

(define (tli-hydrate-cleanup-syntax-id [full-name : (& str)] [leaf? : bool]) : intern.InternSyntaxId
  (intern.intern-syntax-id-from-raw
    (if leaf?
      (let
        [leaf : String (tli-hydrate-symbol-leaf full-name)]
        (tli-hydrate-name (& leaf)))
      (tli-hydrate-name full-name))))

(define (tli-hydrate-struct-cleanup [row : (& tli.TliCleanup)]) : ast.AstStructCleanup
  (match row
    [(Fn full-name)
      (ast.AstStructCleanup.Fn (tli-hydrate-cleanup-syntax-id full-name true))]
    [_ (ast.AstStructCleanup.No)]))

(define (tli-hydrate-enum-cleanup [row : (& tli.TliCleanup)]) : ast.AstEnumCleanup
  (match row
    [(Fn full-name)
      (ast.AstEnumCleanup.Fn (tli-hydrate-cleanup-syntax-id full-name true))]
    [_ (ast.AstEnumCleanup.No)]))

(define (tli-hydrate-field-cleanup [row : (& tli.TliCleanup)]) : ast.AstFieldCleanup
  (match row
    [(No) (ast.AstFieldCleanup.No)]
    [(Owned) (ast.AstFieldCleanup.Owned)]
    [(Fn full-name)
      (ast.AstFieldCleanup.Fn (tli-hydrate-cleanup-syntax-id full-name false))]))

(define (tli-hydrate-payload-cleanup [row : (& tli.TliCleanup)]) : ast.AstVariantPayloadCleanup
  (match row
    [(No) (ast.AstVariantPayloadCleanup.No)]
    [(Owned) (ast.AstVariantPayloadCleanup.Owned)]
    [(Fn full-name)
      (ast.AstVariantPayloadCleanup.Fn
        (tli-hydrate-cleanup-syntax-id full-name false))]))

(define (tli-hydrate-field-aligns
  [fields : (& fields (__tl_dyn-array tli.TliField))]) : ast.AstFieldAligns
  (let
    [last : i64 -1]
    (for [i (iterator.range 0 (array-length fields))]
      (when (> (array-ref fields i).explicit-align 0) (set! last i)))
    (let
      [len : i64 (+ last 1)]
      [out : (__tl_dyn-array i64) (__tl_make-array i64 len)]
      (for [i (iterator.range 0 len)]
        (set! (array-ref out i) (array-ref fields i).explicit-align))
      (ast.AstFieldAligns out))))

(define (tli-hydrate-variant-def [v : (& tli.TliVariant)]) : ast.AstVariantDef
  (let
    [pcount : i64 (array-length v.payloads)]
    [ptypes : ast.AstTypeList (ast.ast-type-list-with-capacity pcount)]
    [pcleanups : (__tl_dyn-array ast.AstVariantPayloadCleanup)
      (__tl_make-array ast.AstVariantPayloadCleanup pcount)]
    (for [p (iterator.range 0 pcount)]
      (ast.ast-type-list-push
        (&mut ptypes)
        (tli-hydrate-type-id (& (array-ref v.payloads p).ty)))
      (set!
        (array-ref pcleanups p)
        (tli-hydrate-payload-cleanup (& (array-ref v.payloads p).cleanup))))
    (ast.AstVariantDef.Def
      (tli-hydrate-name (& v.name))
      ptypes
      (ast.AstVariantPayloadCleanupList pcleanups pcount))))

(define (tli-hydrate-project-type!
  [facts : (&mut TliHydratedFacts)]
  [decls : (&mut ast.AstDeclList)]
  [paths : (&mut ast.AstDeclPathList)]
  [modules : (&mut ast.AstDeclModuleList)]
  [row : (& tli.TliTypeDecl)]
  [source-path : (& str)]
  [mod-id : i64]
  [prov-id : i64]) : unit
  (let
    [name-id : i64 (tli-hydrate-name (& row.name))]
    [nominal-id : i64
      (if (= (string.string-length (& row.module-name)) 0)
        name-id
        (ast.ast-nominal-name-id-key
          (csym.compiler-symbol-module-key-id-by-id mod-id name-id)))]
    [markers : i64 (bit-and row.flags 3)]
    [comptime-only : bool
      (and
        (!= (bit-and row.flags 4) 0)
        (not (string.eq (& row.module-name) "stdlib.comptime")))]
    [unsafe-decl : bool (!= (bit-and row.flags 8) 0)]
    [lifetimes : ast.AstLifetimeList (tli-hydrate-lifetimes (& row.lifetimes))]
    (when
      (> (string.string-length (& row.cleanup-link-symbol)) 0)
      (in-arena
        (unsafe
          (arena.from-raw-handle facts.owner-arena))
        (tli_i64_map.insert-ref!
          (&mut facts.cleanup-link-symbols)
          nominal-id
          (tli-hydrate-name (& row.cleanup-link-symbol)))))
    (match (& row.body)
      [(Struct fields)
        (let
          [fcount : i64 (array-length fields)]
          [fslots : (__tl_dyn-array ast.AstFieldDef)
            (__tl_make-array ast.AstFieldDef fcount)]
          [fnames : (__tl_dyn-array i64) (__tl_make-array i64 fcount)]
          [foffsets : (__tl_dyn-array i64) (__tl_make-array i64 fcount)]
          [struct-markers : i64 markers]
          (for [i (iterator.range 0 fcount)]
            (let
              [fname-id : i64 (tli-hydrate-name (& (array-ref fields i).name))]
              [fty-id : i64 (tli-hydrate-type-id (& (array-ref fields i).ty))]
              [field : ast.AstFieldDef
                (ast.ast-field-def-with-opacity-id
                  (intern.intern-syntax-id-from-raw fname-id)
                  (ast.ty-node-get fty-id)
                  (tli-hydrate-field-cleanup (& (array-ref fields i).cleanup))
                  (array-ref fields i).opaque?)]
              ;; AST bit 3 summarizes the fields. TLI flag bit 3 is unsafe.
              (set!
                struct-markers
                (ast.ast-struct-markers-with-field struct-markers (& field)))
              (set! (array-ref fnames i) fname-id)
              (set! (array-ref foffsets i) (array-ref fields i).byte-offset)
              (set! (array-ref fslots i) field)))
          (let
            [meta : ast.AstDeclMeta
              (tli-hydrate-decl-meta comptime-only struct-markers)]
            [repr : ast.AstStructRepr
              (if (= row.repr-kind 1)
                (ast.AstStructRepr.C
                  row.repr-align
                  (tli-hydrate-field-aligns fields))
                (ast.AstStructRepr.Default))]
            [cleanup : ast.AstStructCleanup
              (tli-hydrate-struct-cleanup (& row.cleanup))]
            [flist : ast.AstFieldDefList (ast.AstFieldDefList fslots fcount)]
            [decl : ast.AstDecl
              (tli-hydrate-wrap-unsafe
                unsafe-decl
                (if (= lifetimes.len 0)
                  (ast.AstDecl.DefStruct meta name-id repr cleanup flist)
                  (ast.AstDecl.DefStructLifetimes
                    meta
                    name-id
                    lifetimes
                    repr
                    cleanup
                    flist)))]
            (tli-hydrate-push-decl!
              decls
              paths
              modules
              decl
              source-path
              mod-id
              prov-id)
            (when
              (or (> row.layout-size 0) (> row.layout-align 0))
              (in-arena
                (unsafe
                  (arena.from-raw-handle facts.owner-arena))
                (let
                  [fnames-copy : (__tl_dyn-array i64)
                    (__tl_make-array i64 fcount)]
                  [foffsets-copy : (__tl_dyn-array i64)
                    (__tl_make-array i64 fcount)]
                  [slot : i64 (layout_vec.len (& facts.type-layouts))]
                  (for [i (iterator.range 0 fcount)]
                    (set! (array-ref fnames-copy i) (array-ref fnames i))
                    (set! (array-ref foffsets-copy i) (array-ref foffsets i)))
                  (layout_vec.push-ref!
                    (&mut facts.type-layouts)
                    (TliHydratedTypeLayout
                      true
                      row.layout-size
                      row.layout-align
                      fnames-copy
                      foffsets-copy))
                  (tli_i64_map.insert-ref!
                    (&mut facts.type-layout-slots)
                    nominal-id
                    slot))))))]
      [(Enum variants)
        (let
          [vcount : i64 (array-length variants)]
          [vslots : (__tl_dyn-array ast.AstVariantDef)
            (__tl_make-array ast.AstVariantDef vcount)]
          (for [i (iterator.range 0 vcount)]
            (set!
              (array-ref vslots i)
              (tli-hydrate-variant-def (& (array-ref variants i)))))
          (let
            [meta : ast.AstDeclMeta
              (tli-hydrate-decl-meta comptime-only markers)]
            [cleanup : ast.AstEnumCleanup
              (tli-hydrate-enum-cleanup (& row.cleanup))]
            [vlist : ast.AstVariantDefList
              (ast.AstVariantDefList vslots vcount)]
            [decl : ast.AstDecl
              (tli-hydrate-wrap-unsafe
                unsafe-decl
                (if (= lifetimes.len 0)
                  (ast.AstDecl.DefEnum meta name-id cleanup vlist)
                  (ast.AstDecl.DefEnumLifetimes
                    meta
                    name-id
                    lifetimes
                    cleanup
                    vlist)))]
            (tli-hydrate-push-decl!
              decls
              paths
              modules
              decl
              source-path
              mod-id
              prov-id)))])))

(define (tli-hydrate-spmd-unary [tag : i64]) : ast.AstUnOp
  (match tag
    [0 (ast.AstUnOp.Neg)]
    [1 (ast.AstUnOp.Not)]
    [_ (ast.AstUnOp.BitNot)]))

(define (tli-hydrate-spmd-binary [tag : i64]) : ast.AstBinOp
  (match tag
    [0 (ast.AstBinOp.Add)]
    [1 (ast.AstBinOp.Sub)]
    [2 (ast.AstBinOp.Mul)]
    [3 (ast.AstBinOp.Div)]
    [4 (ast.AstBinOp.Mod)]
    [5 (ast.AstBinOp.Eq)]
    [6 (ast.AstBinOp.Ne)]
    [7 (ast.AstBinOp.Lt)]
    [8 (ast.AstBinOp.Le)]
    [9 (ast.AstBinOp.Gt)]
    [10 (ast.AstBinOp.Ge)]
    [11 (ast.AstBinOp.And)]
    [12 (ast.AstBinOp.Or)]
    [13 (ast.AstBinOp.BitAnd)]
    [14 (ast.AstBinOp.BitOr)]
    [15 (ast.AstBinOp.BitXor)]
    [16 (ast.AstBinOp.Shl)]
    [_ (ast.AstBinOp.Shr)]))

(define (tli-hydrate-spmd-expr-list
  [pools : ast.AstNodePoolContext]
  [items : (& (__tl_dyn-array tli.TliSpmdExpr))]) : ast.AstExprList
  (let
    [n : i64 (array-length (deref items))]
    [out : ast.AstExprList (ast.ast-expr-list-with-capacity n)]
    (for [i (iterator.range 0 n)]
      (ast.ast-expr-list-push
        (&mut out)
        (tli-hydrate-spmd-expr pools (& (array-ref (deref items) i)))))
    out))

(define (tli-hydrate-spmd-expr
  [pools : ast.AstNodePoolContext]
  [expr : (& tli.TliSpmdExpr)]) : i64
  (let
    [node : ast.AstExpr
      (match expr
        [(tli.TliSpmdExpr.Literal lit)
          (ast.AstExpr.Literal
            (match lit
              [(tli.TliSpmdLiteral.Int n s)
                (ast.AstLiteral.Int n (string.copy s))]
              [(tli.TliSpmdLiteral.Float s)
                (ast.AstLiteral.Float (string.copy s))]
              [(tli.TliSpmdLiteral.Bool b) (ast.AstLiteral.Bool b)]
              [(tli.TliSpmdLiteral.Char c)
                (ast.AstLiteral.Char (cast c : char))]
              [(tli.TliSpmdLiteral.String s)
                (ast.AstLiteral.String (tli-hydrate-name s))]
              [(tli.TliSpmdLiteral.Unit) (ast.AstLiteral.Unit)]))]
        [(tli.TliSpmdExpr.Var s) (ast.AstExpr.Var (tli-hydrate-name s))]
        [(tli.TliSpmdExpr.Unary op inner)
          (ast.AstExpr.Unary
            (tli-hydrate-spmd-unary op)
            (tli-hydrate-spmd-expr pools (& (deref inner))))]
        [(tli.TliSpmdExpr.Binary op l r)
          (ast.AstExpr.Binary
            (tli-hydrate-spmd-binary op)
            (tli-hydrate-spmd-expr pools (& (deref l)))
            (tli-hydrate-spmd-expr pools (& (deref r))))]
        [(tli.TliSpmdExpr.Call callee args)
          (ast.AstExpr.Call
            (tli-hydrate-spmd-expr pools (& (deref callee)))
            (tli-hydrate-spmd-expr-list pools args))]
        [(tli.TliSpmdExpr.If c t e)
          (ast.AstExpr.If
            (tli-hydrate-spmd-expr pools (& (deref c)))
            (tli-hydrate-spmd-expr pools (& (deref t)))
            (tli-hydrate-spmd-expr pools (& (deref e))))]
        [(tli.TliSpmdExpr.Let bindings body)
          (let
            [n : i64 (array-length bindings)]
            [blist : ast.AstLetBindingList
              (ast.ast-let-binding-list-with-capacity n)]
            (for [i (iterator.range 0 n)]
              (let
                [bname : i64 (tli-hydrate-name (& (array-ref bindings i).name))]
                [mty : ast.AstMaybeType
                  (if (array-ref bindings i).has-type
                    (ast.AstMaybeType.Some
                      (tli-hydrate-type (& (array-ref bindings i).ty)))
                    (ast.AstMaybeType.No))]
                [init-id : i64
                  (tli-hydrate-spmd-expr
                    pools
                    (& (deref (array-ref bindings i).init)))]
                (ast.ast-let-binding-list-push
                  (&mut blist)
                  (ast.AstLetBinding.Binding bname mty init-id))))
            (ast.AstExpr.Let
              (box
                (ast.AstLet.Let
                  blist
                  (tli-hydrate-spmd-expr pools (& (deref body)))))))]
        [(tli.TliSpmdExpr.Begin items)
          (ast.AstExpr.Begin (tli-hydrate-spmd-expr-list pools items))]
        [(tli.TliSpmdExpr.Ann e ty)
          (ast.AstExpr.Ann
            (tli-hydrate-spmd-expr pools (& (deref e)))
            (tli-hydrate-type-id ty))]
        [(tli.TliSpmdExpr.Cast e ty)
          (ast.AstExpr.Cast
            (tli-hydrate-spmd-expr pools (& (deref e)))
            (tli-hydrate-type-id ty))]
        [(tli.TliSpmdExpr.ArrayRef a idx)
          (ast.AstExpr.ArrayRef
            (tli-hydrate-spmd-expr pools (& (deref a)))
            (tli-hydrate-spmd-expr pools (& (deref idx))))]
        [(tli.TliSpmdExpr.ArraySet a idx v)
          (ast.AstExpr.ArraySet
            (tli-hydrate-spmd-expr pools (& (deref a)))
            (tli-hydrate-spmd-expr pools (& (deref idx)))
            (tli-hydrate-spmd-expr pools (& (deref v))))]
        [(tli.TliSpmdExpr.StructGet e f)
          (ast.AstExpr.StructGet
            (tli-hydrate-spmd-expr pools (& (deref e)))
            (tli-hydrate-name f))]
        [(tli.TliSpmdExpr.StructSet e f v)
          (ast.AstExpr.StructSet
            (tli-hydrate-spmd-expr pools (& (deref e)))
            (tli-hydrate-name f)
            (tli-hydrate-spmd-expr pools (& (deref v))))]
        [(tli.TliSpmdExpr.Tuple items)
          (ast.AstExpr.Tuple (tli-hydrate-spmd-expr-list pools items))]
        [(tli.TliSpmdExpr.TupleRef e idx)
          (ast.AstExpr.TupleRef (tli-hydrate-spmd-expr pools (& (deref e))) idx)]
        [(tli.TliSpmdExpr.Set p v)
          (ast.AstExpr.Set
            (tli-hydrate-spmd-expr pools (& (deref p)))
            (tli-hydrate-spmd-expr pools (& (deref v))))]
        [(tli.TliSpmdExpr.Borrow is-mut life e)
          (ast.AstExpr.Borrow
            is-mut
            (tli-hydrate-name life)
            (tli-hydrate-spmd-expr pools (& (deref e))))])]
    (ast.ast-node-pool-context-expr-push pools node)))

;; Hydrate a `HAS_SPMD_EXPR` compact body on demand when `foreach` resolves a
;; hydrated stdlib helper, caching the decoded params/ret/body-id in `facts`.
(define (tli-hydrated-facts-resolve-spmd-inline!
  [facts : (&mut TliHydratedFacts)]
  [canonical-id : i64]
  [pools : ast.AstNodePoolContext]) : ast.AstImportedSpmdMetadata
  (let
    [slot : i64 (tli-hydrated-facts-fn-summary-slot facts canonical-id)]
    (when (< slot 0) (return (ast.AstImportedSpmdMetadata.No)))
    (let
      [eflags : i64 (array-ref facts.fn-summaries.slots slot).effect-flags]
      [ir-off : i64 (array-ref facts.fn-summaries.slots slot).inline-ir-offset]
      [ir-len : i64 (array-ref facts.fn-summaries.slots slot).inline-ir-len]
      [ir-sha : (Array u8 32)
        (array-ref facts.fn-summaries.slots slot).inline-ir-sha256]
      [rec-idx : i64 (array-ref facts.fn-summaries.slots slot).record-index]
      [fn-idx : i64 (array-ref facts.fn-summaries.slots slot).fn-index]
      (when
        (or
          (= (bit-and eflags tli.tli-fn-spmd-inlineable) 0)
          (<= ir-len 0)
          (= facts.catalog-ptr 0)
          (< rec-idx 0)
          (< fn-idx 0))
        (return (ast.AstImportedSpmdMetadata.No)))
      (let
        [cached : i64
          (tli_i64_map.get-value-or (& facts.spmd-inline-slots) canonical-id -1)]
        (when
          (>= cached 0)
          (return
            (ast.AstImportedSpmdMetadata.Inline
              (ast.clone-ast-param-list
                (& (array-ref facts.spmd-inline-entries.slots cached).params))
              (deref (& (array-ref facts.spmd-inline-entries.slots cached).ret))
              (array-ref facts.spmd-inline-entries.slots cached).body-id))))
      (let
        [caller-arena : i64 (arena.tl_arena_current)]
        [pool-arena : i64 (ast.ast-node-pool-context-base-arena pools)]
        [expr-arena : i64
          (if (> pool-arena 0)
            pool-arena
            caller-arena)]
        [new-slot : i64
          (in-arena
            (unsafe
              (arena.from-raw-handle facts.owner-arena))
            (let
              [multi : TliMultiCatalog (tli-facts-catalog facts)]
              (tli-multi-hydrate-spmd-inline-slot!
                facts
                (& multi)
                canonical-id
                pools
                expr-arena
                rec-idx
                fn-idx
                ir-off
                ir-len
                (& ir-sha))))]
        (if (< new-slot 0)
          (ast.AstImportedSpmdMetadata.No)
          (ast.AstImportedSpmdMetadata.Inline
            (ast.clone-ast-param-list
              (& (array-ref facts.spmd-inline-entries.slots new-slot).params))
            (deref (& (array-ref facts.spmd-inline-entries.slots new-slot).ret))
            (array-ref facts.spmd-inline-entries.slots new-slot).body-id))))))

(define (tli-hydrated-facts-resolve-spmd-inline-from-ptr!
  [facts-ptr : i64]
  [canonical-id : i64]
  [pools : ast.AstNodePoolContext]) : ast.AstImportedSpmdMetadata
  (if (= facts-ptr 0)
    (ast.AstImportedSpmdMetadata.No)
    (unsafe
      (let
        [fp : (MutPtr TliHydratedFacts)
          (int->ptr (cast facts-ptr : u64) : (MutPtr TliHydratedFacts))]
        [facts : TliHydratedFacts
          (ptr-read (ptr-cast fp : (Ptr TliHydratedFacts)))]
        [before : i64 (spmd_inline_vec.len (& facts.spmd-inline-entries))]
        [result : ast.AstImportedSpmdMetadata
          (tli-hydrated-facts-resolve-spmd-inline!
            (&mut facts)
            canonical-id
            pools)]
        (when
          (!= (spmd_inline_vec.len (& facts.spmd-inline-entries)) before)
          (ptr-write! fp facts))
        result))))

(define (tli-hydrate-imported-spmd-specializations
  [items : (& tlci.TlciSpmdSpecializations)]) : ast.AstImportedSpmdSpecializationList
  (let
    [out : ast.AstImportedSpmdSpecializationList
      (ast.ast-imported-spmd-specialization-list-new)]
    [count : i64 (tlci.tlci-spmd-specializations-len items)]
    (for [index (iterator.range 0 count)]
      (let
        [item : tlci.TlciSpmdSpecialization
          (tlci.tlci-spmd-specializations-ref items index)]
        (ast.ast-imported-spmd-specialization-list-push
          (&mut out)
          (ast.AstImportedSpmdSpecialization
            (intern.intern-id-from-renderable
              (intern.intern-generated-canonical-name item.abi))
            (intern.intern-id-from-renderable
              (intern.intern-generated-canonical-name item.backend))
            item.lanes
            (intern.intern-id-from-renderable
              (intern.intern-generated-canonical-name item.args))
            (intern.intern-id-from-renderable
              (intern.intern-generated-canonical-name item.result))
            item.index-param
            (intern.intern-id-from-renderable
              (intern.intern-generated-canonical-name item.symbol))))))
    out))

(define (tli-hydrate-imported-spmd-callables-for
  [canonical-name : (& str)]
  [items : (& tlci.TlciSpmdCallables)]) : ast.AstImportedSpmdCallableList
  (let
    [out : ast.AstImportedSpmdCallableList
      (ast.ast-imported-spmd-callable-list-new)]
    [count : i64 (tlci.tlci-spmd-callables-len items)]
    (for [index (iterator.range 0 count)]
      (let
        [item : tlci.TlciSpmdCallable
          (tlci.tlci-spmd-callables-ref items index)]
        (when
          (string.eq (& item.name) canonical-name)
          (ast.ast-imported-spmd-callable-list-push
            (&mut out)
            (ast.AstImportedSpmdCallable
              (intern.intern-id-from-renderable
                (intern.intern-generated-canonical-name item.signature))
              (tli-hydrate-imported-spmd-specializations
                (& item.specializations)))))))
    out))

(define (tli-hydrate-imported-spmd-metadata
  [is-stdlib : bool]
  [package-name : (& str)]
  [package-version : (& str)]
  [spmd-callables : (& tlci.TlciSpmdCallables)]
  [row : (& tli.TliFnDecl)]) : ast.AstImportedSpmdMetadata
  (if (or is-stdlib row.is-extern (= (string.string-length package-name) 0))
    (ast.AstImportedSpmdMetadata.No)
    (let
      [canonical : String
        (if (> (string.string-length (& row.module-name)) 0)
          (str_cat.str-cat
            (string.copy (& row.module-name))
            "/"
            (string.copy (& row.name)))
          (str_cat.str-cat
            (string.copy package-name)
            "/"
            (string.copy (& row.name))))]
      [callables : ast.AstImportedSpmdCallableList
        (if (= row.meta-kind 2)
          (tli-hydrate-imported-spmd-callables-for (& canonical) spmd-callables)
          (ast.ast-imported-spmd-callable-list-new))]
      (ast.AstImportedSpmdMetadata.Package
        (string.copy package-name)
        (string.copy package-version)
        (intern.intern-id-from-renderable
          (intern.intern-generated-canonical-name canonical))
        (box callables)))))

(define (tli-hydrate-record-fn-summary!
  [facts : (&mut TliHydratedFacts)]
  [mod-id : i64]
  [name-id : i64]
  [summary : (& tli.TliFnSummary)]
  [archive-sym-id : i64]
  [is-extern : bool]
  [program-shadowed : bool]
  [record-index : i64]
  [fn-index : i64]) : unit
  (in-arena
    (unsafe
      (arena.from-raw-handle facts.owner-arena))
    (let
      [canonical-id : i64
        (csym.compiler-symbol-module-key-id-by-id mod-id name-id)]
      [slot : i64 (fn_summary_vec.len (& facts.fn-summaries))]
      [row : TliHydratedFnSummaryRow
        (tli-hydrate-summary-row
          summary
          facts.arena-call-set-base
          (& facts.record-write-sets)
          archive-sym-id
          is-extern
          program-shadowed
          record-index
          fn-index)]
      (when program-shadowed (set! facts.any-fn-program-shadow true))
      (fn_summary_vec.push-ref! (&mut facts.fn-summaries) row)
      (tli_i64_map.insert-ref! (&mut facts.fn-summary-slots) canonical-id slot)
      (unless
        is-extern
        (tli_i64_map.insert-ref!
          (&mut facts.fn-summary-by-link-slots)
          archive-sym-id
          slot)))))

(define (tli-hydrate-fn-meta [flags : i64]) : ast.AstDeclMeta
  (tli-hydrate-decl-meta
    (!= (bit-and flags 2) 0)
    (bit-or
      (if (!= (bit-and flags tli.tli-fn-must-use) 0)
        1
        0)
      (if (!= (bit-and flags tli.tli-fn-cold) 0)
        ast.ast-decl-cold-bit
        0))))

(define (tli-hydrate-project-fn-with-context!
  [facts : (&mut TliHydratedFacts)]
  [decls : (&mut ast.AstDeclList)]
  [paths : (&mut ast.AstDeclPathList)]
  [modules : (&mut ast.AstDeclModuleList)]
  [row : (& tli.TliFnDecl)]
  [is-stdlib : bool]
  [package-name : (& str)]
  [package-version : (& str)]
  [spmd-callables : (& tlci.TlciSpmdCallables)]
  [source-path : (& str)]
  [module-name : (& str)]
  [mod-id : i64]
  [prov-id : i64]
  [record-index : i64]
  [fn-index : i64]) : i64
  (let
    [fn-info : TliHydratedFunction
      (tli-hydrate-function row module-name mod-id)]
    [eflags : i64 row.summary.effect-flags]
    [unsafe-decl : bool (!= (bit-and eflags 1) 0)]
    [meta : ast.AstDeclMeta (tli-hydrate-fn-meta eflags)]
    [archive-sym : String
      (tli-hydrate-archive-fn-symbol-with-mode is-stdlib source-path row)]
    [archive-sym-id : i64
      (tli-hydrate-name-or-known
        (& archive-sym)
        (& row.link-symbol)
        fn-info.link-symbol)]
    [ext-flags : i64
      (if row.is-extern
        row.extern-flags
        (ast.ast-extern-metadata-flags
          false
          (string.eq (& archive-sym) (& row.name))))]
    [spmd-meta : ast.AstImportedSpmdMetadata
      (tli-hydrate-imported-spmd-metadata
        is-stdlib
        package-name
        package-version
        spmd-callables
        row)]
    [ext-meta : ast.AstExternMetadata
      (ast.AstExternMetadata.Metadata
        fn-info.abi
        (intern.intern-id-from-renderable archive-sym-id)
        (tli-hydrate-link-inputs (& row.extern-link-inputs))
        ext-flags
        spmd-meta)]
    [decl : ast.AstDecl
      (tli-hydrate-wrap-unsafe
        unsafe-decl
        (ast.AstDecl.Extern
          meta
          fn-info.name
          (ast.AstExternKind.Function)
          (box ext-meta)
          (ast.ty-node-get fn-info.signature-id)))]
    (tli-hydrate-push-decl! decls paths modules decl source-path mod-id prov-id)
    (tli-hydrate-record-fn-summary!
      facts
      mod-id
      fn-info.name
      (& row.summary)
      archive-sym-id
      row.is-extern
      (tli-hydrate-fn-params-shadow-program? (& row.params))
      record-index
      fn-index)
    (if row.is-extern
      -1
      archive-sym-id)))

(define (tli-hydrate-fn-params-shadow-program?
  [params : (& (__tl_dyn-array tli.TliParam))]) : bool
  (for [index (iterator.range 0 (array-length (deref params)))]
    (when
      (string.eq (& (array-ref (deref params) index).name) "program")
      (return true)))
  false)

(define (tli-hydrate-copy-global-writes
  [sets : (& (__tl_dyn-array (__tl_dyn-array TliHydratedGlobalWrite)))]
  [set : i64]) : (__tl_dyn-array TliHydratedGlobalWrite)
  (if (< set 0)
    (__tl_make-array TliHydratedGlobalWrite 0)
    (let
      [out : (__tl_dyn-array TliHydratedGlobalWrite)
        (__tl_make-array
          TliHydratedGlobalWrite
          (array-length (array-ref (deref sets) set)))]
      (for [i (iterator.range 0 (array-length out))]
        (set! (array-ref out i) (array-ref (array-ref (deref sets) set) i)))
      out)))

;; `record-index` is the owning module's multi-catalog gid; with `fn-index` it
;; names the row whose compact body O2 / SPMD hydration decodes on demand.
(define (tli-hydrate-summary-row
  [summary : (& tli.TliFnSummary)]
  [call-set-base : i64]
  [write-sets : (& (__tl_dyn-array (__tl_dyn-array TliHydratedGlobalWrite)))]
  [link-symbol-id : i64]
  [is-extern : bool]
  [program-shadowed : bool]
  [record-index : i64]
  [fn-index : i64]) : TliHydratedFnSummaryRow
  (let
    [extra-len : i64 (array-length summary.arena-arg-store-extra)]
    [extra-copy : (__tl_dyn-array i64) (__tl_make-array i64 extra-len)]
    (for [i (iterator.range 0 extra-len)]
      (set!
        (array-ref extra-copy i)
        (array-ref summary.arena-arg-store-extra i)))
    (TliHydratedFnSummaryRow
      summary.effect-flags
      summary.arena-arg-store-mask
      extra-copy
      (if (< summary.arena-call-set 0)
        -1
        (+ call-set-base summary.arena-call-set))
      (tli-hydrate-copy-global-writes write-sets summary.global-write-set)
      (tli-hydrate-copy-global-writes write-sets summary.spawn-write-set)
      (tli-hydrate-copy-global-writes write-sets summary.spawn-read-set)
      (if (< summary.spawn-call-set 0)
        -1
        (+ call-set-base summary.spawn-call-set))
      link-symbol-id
      summary.call-memory
      summary.call-clean
      summary.return-alias
      summary.inline-ir-offset
      summary.inline-ir-len
      summary.inline-ir-sha256
      is-extern
      program-shadowed
      record-index
      fn-index)))

(define (tli-hydrate-project-dispatch!
  [facts : (&mut TliHydratedFacts)]
  [decls : (&mut ast.AstDeclList)]
  [paths : (&mut ast.AstDeclPathList)]
  [modules : (&mut ast.AstDeclModuleList)]
  [row : (& tli.TliDispatchDecl)]
  [is-stdlib : bool]
  [package-name : (& str)]
  [package-version : (& str)]
  [source-path : (& str)]
  [mod-id : i64]
  [prov-id : i64]) : i64
  (let
    [name-id : i64 (tli-hydrate-name (& row.name))]
    [unsafe-decl : bool (!= (bit-and row.flags 1) 0)]
    [meta : ast.AstDeclMeta (tli-hydrate-decl-meta false 0)]
    [archive-sym : String
      (tli-hydrate-archive-dispatch-symbol-with-mode is-stdlib source-path row)]
    [archive-sym-id : i64 (tli-hydrate-name (& archive-sym))]
    [ext-flags : i64
      (ast.ast-extern-metadata-flags
        false
        (string.eq (& archive-sym) (& row.name)))]
    [spmd-meta : ast.AstImportedSpmdMetadata
      (if (or is-stdlib (= (string.string-length package-name) 0))
        (ast.AstImportedSpmdMetadata.No)
        (let
          [canonical : String
            (if (> (string.string-length (& row.module-name)) 0)
              (str_cat.str-cat
                (string.copy (& row.module-name))
                "/"
                (string.copy (& row.name)))
              (str_cat.str-cat
                (string.copy package-name)
                "/"
                (string.copy (& row.name))))]
          (ast.AstImportedSpmdMetadata.Package
            (string.copy package-name)
            (string.copy package-version)
            (intern.intern-id-from-renderable
              (intern.intern-generated-canonical-name canonical))
            (box (ast.ast-imported-spmd-callable-list-new)))))]
    [ext-meta : ast.AstExternMetadata
      (ast.AstExternMetadata.Metadata
        (ast.AstExternAbi.TypeLisp)
        (intern.intern-id-from-renderable archive-sym-id)
        (ast.ast-extern-link-input-list-new)
        ext-flags
        spmd-meta)]
    [sig : ast.AstType (tli-hydrate-type (& row.signature))]
    [decl : ast.AstDecl
      (tli-hydrate-wrap-unsafe
        unsafe-decl
        (ast.AstDecl.Extern
          meta
          name-id
          (ast.AstExternKind.Function)
          (box ext-meta)
          sig))]
    (tli-hydrate-push-decl! decls paths modules decl source-path mod-id prov-id)
    ;; The joined variant summary lets O2 external summaries cover calls
    ;; to the dispatch's archive symbol too.
    (tli-hydrate-record-fn-summary!
      facts
      mod-id
      name-id
      (& row.summary)
      archive-sym-id
      false
      false
      -1
      -1)
    archive-sym-id))

(define (tli-hydrate-project-value-with-mode!
  [pools : ast.AstNodePoolContext]
  [decls : (&mut ast.AstDeclList)]
  [paths : (&mut ast.AstDeclPathList)]
  [modules : (&mut ast.AstDeclModuleList)]
  [row : (& tli.TliValueDecl)]
  [is-stdlib : bool]
  [source-path : (& str)]
  [mod-id : i64]
  [prov-id : i64]) : i64
  (let
    [val-info : TliHydratedValue (tli-hydrate-value row)]
    [comptime-only : bool (!= (bit-and row.flags 1) 0)]
    [unsafe-decl : bool (!= (bit-and row.flags 2) 0)]
    [has-const : bool
      (match (& row.const-value)
        [(None) false]
        [_ true])]
    [meta : ast.AstDeclMeta (tli-hydrate-decl-meta comptime-only 0)]
    [ty : ast.AstType (ast.ty-node-get val-info.type-id)]
    (if (and comptime-only has-const (not row.is-extern))
      (let
        [expr-id : i64
          (tli-hydrate-const-expr pools (& row.const-value) (& row.ty))]
        [decl : ast.AstDecl
          (tli-hydrate-wrap-unsafe
            unsafe-decl
            (ast.AstDecl.Def meta val-info.name (Some ty) expr-id))]
        (tli-hydrate-push-decl!
          decls
          paths
          modules
          decl
          source-path
          mod-id
          prov-id)
        ;; Startup ownership also includes comptime constants.
        (tli-hydrate-name
          (&
            (tli-hydrate-archive-value-symbol-with-mode
              is-stdlib
              source-path
              row))))
      (let
        [archive-sym : String
          (tli-hydrate-archive-value-symbol-with-mode is-stdlib source-path row)]
        [archive-sym-id : i64 (tli-hydrate-name (& archive-sym))]
        [abi : ast.AstExternAbi
          (if row.is-extern
            (ast.AstExternAbi.C)
            (ast.AstExternAbi.TypeLisp))]
        [ext-meta : ast.AstExternMetadata
          (ast.AstExternMetadata.Metadata
            abi
            (intern.intern-id-from-renderable archive-sym-id)
            (tli-hydrate-link-inputs (& row.extern-link-inputs))
            (+
              (ast.ast-extern-metadata-flags
                false
                (string.eq (& archive-sym) (& row.name)))
              ;; The library global has a runtime initializer, so a
              ;; memory-class value is stored inline in its cell.
              (if (and (not row.is-extern) (!= (bit-and row.flags 4) 0))
                ast.ast-extern-metadata-flag-runtime-cell
                0))
            (ast.AstImportedSpmdMetadata.No))]
        [decl : ast.AstDecl
          (tli-hydrate-wrap-unsafe
            unsafe-decl
            (ast.AstDecl.Extern
              meta
              val-info.name
              (ast.AstExternKind.Value)
              (box ext-meta)
              ty))]
        (tli-hydrate-push-decl!
          decls
          paths
          modules
          decl
          source-path
          mod-id
          prov-id)
        archive-sym-id))))

(define (tli-hydrate-macro-param [p : (& tli.TliMacroParam)]) : ast.AstMacroParam
  (let
    [kcount : i64 (array-length p.type-kinds)]
    [kslots : (__tl_dyn-array i64) (__tl_make-array i64 kcount)]
    (for [k (iterator.range 0 kcount)]
      (set!
        (array-ref kslots k)
        (tli-hydrate-name
          (& (tli.tli-macro-type-kind-name (array-ref p.type-kinds k))))))
    (ast.AstMacroParam.Param
      (tli-hydrate-name (& p.name))
      (tli-hydrate-type (& p.ty))
      p.is-by-ref
      (ast.AstMacroTypeKindList kslots kcount))))

(define (tli-hydrate-project-macro!
  [facts : (&mut TliHydratedFacts)]
  [dummy-body-id : i64]
  [decls : (&mut ast.AstDeclList)]
  [paths : (&mut ast.AstDeclPathList)]
  [modules : (&mut ast.AstDeclModuleList)]
  [row : (& tli.TliMacroHandle)]
  [source-sha256 : (& (Array u8 32))]
  [source-cfg-names : (& (__tl_dyn-array String))]
  [source-path : (& str)]
  [source-path-id : i64]
  [mod-id : i64]
  [prov-id : i64]) : unit
  (let
    [pcount : i64 (array-length row.params)]
    [pslots : (__tl_dyn-array ast.AstMacroParam)
      (__tl_make-array ast.AstMacroParam pcount)]
    (for [i (iterator.range 0 pcount)]
      (set!
        (array-ref pslots i)
        (tli-hydrate-macro-param (& (array-ref row.params i)))))
    (let
      [name-id : i64 (tli-hydrate-name (& row.name))]
      [ret-ty : ast.AstType
        (cond
          [(= row.result-kind (cast 2 : u8))
            (ast.AstType.Var (tli-hydrate-name "Module"))]
          [(= row.result-kind (cast 1 : u8))
            (ast.AstType.Var (tli-hydrate-name "Decls"))]
          [else (ast.AstType.Expr)])]
      [decl : ast.AstDecl
        (ast.AstDecl.DefMacro
          (ast.ast-decl-meta-runtime-with-aggregate-markers 0)
          name-id
          (ast.AstMacroParamList pslots pcount)
          ret-ty
          dummy-body-id)]
      [identity-id : i64 (tli-hydrate-name (& row.identity))]
      [slot : i64 (macro_vec.len (& facts.macros))]
      (tli-hydrate-push-decl!
        decls
        paths
        modules
        decl
        source-path
        mod-id
        prov-id)
      (in-arena
        (unsafe
          (arena.from-raw-handle facts.owner-arena))
        (macro_vec.push-ref!
          (&mut facts.macros)
          (TliHydratedMacroEntry
            identity-id
            row.flags
            row.result-kind
            row.tlci-entry-index
            row.tlci-catalog-sha256
            mod-id
            source-path-id
            (deref source-sha256)
            (tli-hydrate-string-array-copy source-cfg-names)
            0
            -1
            false))
        (tli_i64_map.insert-ref! (&mut facts.macro-slots) identity-id slot)))))

(define (tli-hydrate-default-module-alias [module-name : (& str)]) : String
  (let
    [n : i64 (string.string-length module-name)]
    [dot : i64 (- n 1)]
    (while (and (>= dot 0) (not (= (string.string-ref module-name dot) '.')))
      (-= dot 1))
    (if (< dot 0)
      (string.copy module-name)
      (string.substring module-name (+ dot 1) (- n (+ dot 1))))))

(define (tli-hydrate-project-import!
  [decls : (&mut ast.AstDeclList)]
  [paths : (&mut ast.AstDeclPathList)]
  [modules : (&mut ast.AstDeclModuleList)]
  [imp : (& tli.TliImport)]
  [source-path : (& str)]
  [mod-id : i64]
  [prov-id : i64]) : unit
  (when
    (and (>= imp.kind 0) (<= imp.kind 2))
    (let
      [target-id : i64 (tli-hydrate-name (& imp.module-name))]
      [kind : ast.AstImportKind
        (cond
          [(= imp.kind 1) (ast.AstImportKind.ModuleAll)]
          [(= imp.kind 2)
            (ast.AstImportKind.ModuleItem (tli-hydrate-name (& imp.item)))]
          [else (ast.AstImportKind.Module)])]
      [alias : ast.AstMaybeImportAlias
        (cond
          [(> (string.string-length (& imp.alias)) 0)
            (Some (tli-hydrate-name (& imp.alias)))]
          [(= imp.kind 1) (Some (tli-hydrate-name ""))]
          [(= imp.kind 2) (Some (tli-hydrate-name (& imp.item)))]
          [else
            (let
              [def-alias : String
                (tli-hydrate-default-module-alias (& imp.module-name))]
              (if (> (string.string-length (& def-alias)) 0)
                (Some (tli-hydrate-name (& def-alias)))
                No))])]
      [decl : ast.AstDecl
        (ast.AstDecl.Import
          (ast.ast-decl-meta-runtime-with-aggregate-markers 0)
          (ast.AstImportSpec.Spec
            kind
            (string.copy (& imp.module-name))
            (Some target-id)
            alias
            (box (ast.AstSourceSpan 0 0 0 0))))]
      (tli-hydrate-push-decl!
        decls
        paths
        modules
        decl
        source-path
        mod-id
        prov-id))))

(define (tli-hydrate-string-starts-with? [text : (& str)] [prefix : (& str)]) : bool
  (let
    [tlen : i64 (string.string-length text)]
    [plen : i64 (string.string-length prefix)]
    (if (< tlen plen)
      false
      (begin
        (for [i (iterator.range 0 plen)]
          (when
            (!= (string.string-ref text i) (string.string-ref prefix i))
            (return false)))
        true))))

(define (tli-hydrate-physical-path
  [is-stdlib : bool]
  [package-name : (& str)]
  [package-root : (& str)]
  [source-path : (& str)]) : String
  (let
    [root-len : i64 (string.string-length package-root)]
    [pkg-len : i64 (string.string-length package-name)]
    [src-len : i64 (string.string-length source-path)]
    (if (or is-stdlib (= root-len 0) (= pkg-len 0))
      (string.copy source-path)
      (if (and
        (> src-len (+ pkg-len 1))
        (tli-hydrate-string-starts-with? source-path package-name)
        (= (string.string-ref source-path pkg-len) '/'))
        (let
          [rel : String
            (string.substring
              source-path
              (+ pkg-len 1)
              (- src-len (+ pkg-len 1)))]
          [last : char (string.string-ref package-root (- root-len 1))]
          (if (or (= last '/') (= last '\\'))
            (str_cat.str-cat (string.copy package-root) rel)
            (str_cat.str-cat (string.copy package-root) "/" rel)))
        (string.copy source-path)))))

(define (tli-hydrate-provenance-path
  [is-stdlib : bool]
  [physical-path : (& str)]) : String
  (if is-stdlib
    (str_cat.str-cat "<tli-stdlib>:" (string.copy physical-path))
    (string.copy physical-path)))

(define (tli-hydrate-strip-stdlib-provenance-prefix [path : (& str)]) : String
  (let
    [prefix : String "<tli-stdlib>:"]
    [plen : i64 (string.string-length (& prefix))]
    [len : i64 (string.string-length path)]
    (if (and (>= len plen) (tli-hydrate-string-starts-with? path (& prefix)))
      (string.substring path plen (- len plen))
      (string.copy path))))

;; Append the record's arena call types and sets to the facts, set indices
;; rebased onto the facts' types, and note where its sets begin. Hydrate the
;; record's global write sets for its summaries.
(define (tli-hydrate-record-call-sets!
  [facts : (&mut TliHydratedFacts)]
  [record : (& record tli.TliModuleRecord)]) : unit
  (let
    [type-base : i64 (call_type_vec.len (& facts.arena-call-types))]
    (set!
      facts.arena-call-set-base
      (archive_symbols_vec.len (& facts.arena-call-sets)))
    (for [i (iterator.range 0 (array-length record.arena-call-types))]
      (call_type_vec.push-ref!
        (&mut facts.arena-call-types)
        (tli.tli-clone-type (& (array-ref record.arena-call-types i)))))
    (for [i (iterator.range 0 (array-length record.arena-call-sets))]
      (let
        [set (& (array-ref record.arena-call-sets i))]
        [out : (__tl_dyn-array i64)
          (__tl_make-array i64 (array-length (deref set)))]
        (for [k (iterator.range 0 (array-length out))]
          (set! (array-ref out k) (+ type-base (array-ref (deref set) k))))
        (archive_symbols_vec.push-ref! (&mut facts.arena-call-sets) out)))
    (set!
      facts.record-write-sets
      (__tl_make-array
        (__tl_dyn-array TliHydratedGlobalWrite)
        (array-length record.global-write-sets)))
    (for [i (iterator.range 0 (array-length record.global-write-sets))]
      (let
        [set (& (array-ref record.global-write-sets i))]
        [out : (__tl_dyn-array TliHydratedGlobalWrite)
          (__tl_make-array TliHydratedGlobalWrite (array-length (deref set)))]
        (for [k (iterator.range 0 (array-length out))]
          (set!
            (array-ref out k)
            (TliHydratedGlobalWrite
              (tli-hydrate-name (& (array-ref (deref set) k).symbol))
              (array-ref (deref set) k).flags)))
        (set! (array-ref facts.record-write-sets i) out)))))

(define (tli-demand-cleanup!
  [facts : (&mut TliHydratedFacts)]
  [cleanup : (& tli.TliCleanup)]) : unit
  (match cleanup
    [(Fn name)
      (tli_i64_map.insert-ref!
        (&mut facts.demand)
        (intern.intern-syntax-id-value
          (tli-hydrate-cleanup-syntax-id name true))
        1)]
    [_ unit]))

(define (tli-demand-name! [facts : (&mut TliHydratedFacts)] [name : i64]) : unit
  (tli_i64_map.insert-ref! (&mut facts.demand) name 1))

(define (tli-demanded? [facts : (& TliHydratedFacts)] [name : i64]) : bool
  (tli_i64_map.contains? (& facts.demand) name))

(define (tli-demand-type-cleanups!
  [facts : (&mut TliHydratedFacts)]
  [ty : (& ty tli.TliTypeDecl)]) : unit
  (tli-demand-cleanup! facts (& ty.cleanup))
  (match ty.body
    [(Struct fields)
      (for [i (iterator.range 0 (array-length fields))]
        (tli-demand-cleanup! facts (& (array-ref fields i).cleanup)))]
    [(Enum variants)
      (for [i (iterator.range 0 (array-length variants))]
        (let
          [variant (& (array-ref variants i))]
          (for [k (iterator.range 0 (array-length variant.payloads))]
            (tli-demand-cleanup!
              facts
              (& (array-ref variant.payloads k).cleanup)))))]))

(define (tli-hydrate-project-record-with-context!
  [facts : (&mut TliHydratedFacts)]
  [pools : ast.AstNodePoolContext]
  [dummy-body-id : i64]
  [decls : (&mut ast.AstDeclList)]
  [paths : (&mut ast.AstDeclPathList)]
  [modules : (&mut ast.AstDeclModuleList)]
  [record : (& tli.TliModuleRecord)]
  [slot-index : i64]
  [defer : bool]
  [is-stdlib : bool]
  [package-name : (& str)]
  [package-version : (& str)]
  [package-root : (& str)]
  [spmd-callables : (& tlci.TlciSpmdCallables)]
  [source-cfg-names : (& (__tl_dyn-array String))]) : unit
  (let
    [base : i64 (ast.ast-decl-list-len decls)]
    [mod-id : i64 (tli-hydrate-name (& record.name))]
    [source-path : String (string.copy (& record.source-path))]
    [physical-path : String
      (tli-hydrate-physical-path
        is-stdlib
        package-name
        package-root
        (& source-path))]
    [prov-path : String
      (tli-hydrate-provenance-path is-stdlib (& physical-path))]
    [prov-id : i64 (tli-hydrate-name (& prov-path))]
    [fn-count : i64 (array-length record.functions)]
    [val-count : i64 (array-length record.values)]
    [archive-symbols : (__tl_dyn-array i64)
      (in-arena
        (unsafe
          (arena.from-raw-handle facts.owner-arena))
        (__tl_make-array
          i64
          (+ fn-count val-count (array-length record.dispatches))))]
    (in-arena
      (unsafe
        (arena.from-raw-handle facts.owner-arena))
      (tli_i64_map.insert-ref! (&mut facts.hydrated-modules) mod-id prov-id)
      (tli-hydrate-record-call-sets! facts record))
    (tli-hydrate-push-decl!
      decls
      paths
      modules
      (ast.ast-decl-module-id mod-id)
      (& physical-path)
      mod-id
      prov-id)
    (for [i (iterator.range 0 (array-length record.imports))]
      (tli-hydrate-project-import!
        decls
        paths
        modules
        (& (array-ref record.imports i))
        (& physical-path)
        mod-id
        prov-id))
    (for [i (iterator.range 0 (array-length record.types))]
      (when
        defer
        (in-arena
          (unsafe
            (arena.from-raw-handle facts.owner-arena))
          (tli-demand-type-cleanups! facts (& (array-ref record.types i)))))
      (tli-hydrate-project-type!
        facts
        decls
        paths
        modules
        (& (array-ref record.types i))
        (& physical-path)
        mod-id
        prov-id))
    (for [i (iterator.range 0 (array-length record.functions))]
      (let
        [row (& (array-ref record.functions i))]
        (if (and
          defer
          (not row.is-extern)
          (= row.meta-kind 0)
          (= row.abi 0)
          (= (array-length row.extern-link-inputs) 0)
          (=
            (bit-and
              row.summary.effect-flags
              (bit-or tli.tli-fn-arena-callback tli.tli-fn-spawn-callback))
            0))
          (let
            [name : i64 (tli-hydrate-name (& row.name))]
            [link : String
              (tli-hydrate-archive-fn-symbol-with-mode
                true
                (& physical-path)
                row)]
            [link-id : i64 (tli-hydrate-name (& link))]
            (set! (array-ref archive-symbols i) link-id)
            (in-arena
              (unsafe
                (arena.from-raw-handle facts.owner-arena))
              (deferred_vec.push-ref!
                (&mut facts.deferred)
                (TliDeferredFn
                  (fn_summary_vec.len (& facts.fn-summaries))
                  mod-id
                  prov-id
                  name
                  (- (ast.ast-decl-list-len decls) base))))
            (tli-hydrate-record-fn-summary!
              facts
              mod-id
              name
              (& row.summary)
              link-id
              false
              (tli-hydrate-fn-params-shadow-program? (& row.params))
              slot-index
              i))
          (set!
            (array-ref archive-symbols i)
            (tli-hydrate-project-fn-with-context!
              facts
              decls
              paths
              modules
              row
              is-stdlib
              package-name
              package-version
              spmd-callables
              (& physical-path)
              (& record.name)
              mod-id
              prov-id
              slot-index
              i)))))
    (for [i (iterator.range 0 (array-length record.dispatches))]
      (set!
        (array-ref archive-symbols (+ fn-count val-count i))
        (tli-hydrate-project-dispatch!
          facts
          decls
          paths
          modules
          (& (array-ref record.dispatches i))
          is-stdlib
          package-name
          package-version
          (& physical-path)
          mod-id
          prov-id)))
    (for [i (iterator.range 0 (array-length record.values))]
      (set!
        (array-ref archive-symbols (+ fn-count i))
        (tli-hydrate-project-value-with-mode!
          pools
          decls
          paths
          modules
          (& (array-ref record.values i))
          is-stdlib
          (& physical-path)
          mod-id
          prov-id)))
    (in-arena
      (unsafe
        (arena.from-raw-handle facts.owner-arena))
      (archive_symbols_vec.push-ref!
        (&mut facts.archive-symbols)
        archive-symbols))
    (when
      (> (array-length record.macros) 0)
      (let
        [source-path-id : i64 (tli-hydrate-name (& source-path))]
        (for [i (iterator.range 0 (array-length record.macros))]
          (tli-hydrate-project-macro!
            facts
            dummy-body-id
            decls
            paths
            modules
            (& (array-ref record.macros i))
            (& record.source-sha256)
            source-cfg-names
            (& physical-path)
            source-path-id
            mod-id
            prov-id))))))

(defenum TliProjectClosureResult
  (Ok
    ast.AstDeclList
    ast.AstDeclPathList
    ast.AstDeclModuleList
    sym_i64_env.SymI64Env)
  (Err tli.TliDecodeFailure))

(defenum TliOptionalDigest
  (Some (Array u8 32))
  (None))

(defenum TliMultiAttachResult
  (Ok i64)
  (Err String))

(defstruct TliMultiBundle
  (arena i64)
  (owns-arena bool)
  (is-stdlib bool)
  (package-name String)
  (package-version String)
  (package-root String)
  (archive-path String)
  (spmd-callables tlci.TlciSpmdCallables)
  (directory codec.TliDirectory)
  (cfg-digest (Array u8 32))
  (cfg-names (__tl_dyn-array String))
  (records (__tl_dyn-array tli.TliModuleRecord))
  (record-decoded (__tl_dyn-array bool))
  (owned-bytes-cell (__tl_dyn-array i64))
  (hydrated-any bool)
  (base-gid i64))

(import (vector.vector TliMultiBundle core) as tli_bundle_vec)

(defstruct TliMultiCatalog
  (root-arena i64)
  (bundles tli_bundle_vec.Vec)
  (has-stdlib-bundle bool)
  (stdlib-bundle-index i64)
  (module-to-gid tli_str_map.Map)
  (gid-bundle tli_i64_vec.Vec)
  (gid-local tli_i64_vec.Vec)
  (states tli_i64_vec.Vec)
  (startup-order tli_i64_vec.Vec)
  (projected-cursor i64)
  (pending-source-stdlib tli_svec.Vec)
  (failed bool))

(define (tli-hydrate-digest-zero? [digest : (& (Array u8 32))]) : bool
  (for [i (iterator.range 0 32)]
    (when (!= (array-ref (deref digest) i) (cast 0 : u8)) (return false)))
  true)

(define (tli-multi-catalog-new [root-arena : i64]) : TliMultiCatalog
  (in-arena
    (unsafe
      (arena.from-raw-handle root-arena))
    (TliMultiCatalog
      root-arena
      (tli_bundle_vec.new)
      false
      -1
      (tli_str_map.with-capacity 256)
      (tli_i64_vec.new)
      (tli_i64_vec.new)
      (tli_i64_vec.new)
      (tli_i64_vec.new)
      0
      (tli_svec.new)
      false)))

;; The active cfg names a bundle was opened under, owned by the catalog arena.
(define (tli-hydrate-cfg-names [cfgs : sym_i64_env.SymI64Env]) : (__tl_dyn-array
    String)
  (let
    [snapshot : cfg_core.CompilerCfgSnapshot
      (cfg_core.compiler-cfg-snapshot-from-env cfgs)]
    [active : i64 0]
    (for [index (iterator.range 0 snapshot.len)]
      (when (!= (array-ref snapshot.values index) 0) (+= active 1)))
    (let
      [out : (__tl_dyn-array String) (__tl_make-array String active)]
      [slot : i64 0]
      (for [index (iterator.range 0 snapshot.len)]
        (when
          (!= (array-ref snapshot.values index) 0)
          (set!
            (array-ref out slot)
            (string.copy (& (array-ref snapshot.slots index))))
          (+= slot 1)))
      out)))

(define (tli-hydrate-string-array-copy [items : (& (__tl_dyn-array String))]) : (__tl_dyn-array
    String)
  (let
    [n : i64 (array-length (deref items))]
    [out : (__tl_dyn-array String) (__tl_make-array String n)]
    (for [index (iterator.range 0 n)]
      (set!
        (array-ref out index)
        (string.copy (& (array-ref (deref items) index)))))
    out))

(define (tli-multi-catalog-attach-bundle-with-storage!
  [multi : (&mut TliMultiCatalog)]
  [bundle-arena : i64]
  [owns-arena : bool]
  [is-stdlib : bool]
  [package-name : String]
  [package-version : String]
  [package-root : String]
  [archive-path : String]
  [spmd-callables : tlci.TlciSpmdCallables]
  [directory : codec.TliDirectory]
  [cfg-digest : (& (Array u8 32))]
  [cfgs : sym_i64_env.SymI64Env]
  [records : (__tl_dyn-array tli.TliModuleRecord)]
  [record-decoded : (__tl_dyn-array bool)]
  [owned-bytes-cell : (__tl_dyn-array i64)]) : TliMultiAttachResult
  (when
    (and is-stdlib multi.has-stdlib-bundle)
    (return (TliMultiAttachResult.Err "duplicate stdlib TLI bundle")))
  (let
    [count : i64 (array-length directory.entries)]
    (for [local (iterator.range 0 count)]
      (let
        [mod-name (& (array-ref directory.entries local).name)]
        (when
          (tli_str_map.contains? (& multi.module-to-gid) (string.copy mod-name))
          (return
            (TliMultiAttachResult.Err
              (str_cat.str-cat
                "duplicate TLI module name: "
                (string.copy mod-name)))))))
    (let
      [base-gid : i64 (tli_i64_vec.len (& multi.gid-bundle))]
      [bundle-index : i64 (tli_bundle_vec.len (& multi.bundles))]
      (in-arena
        (unsafe
          (arena.from-raw-handle multi.root-arena))
        (for [local (iterator.range 0 count)]
          (let
            [mod-name : String
              (string.copy (& (array-ref directory.entries local).name))]
            (tli_str_map.insert-ref!
              (&mut multi.module-to-gid)
              mod-name
              (+ base-gid local))
            (tli_i64_vec.push-ref! (&mut multi.gid-bundle) bundle-index)
            (tli_i64_vec.push-ref! (&mut multi.gid-local) local)
            (tli_i64_vec.push-ref! (&mut multi.states) 0)))
        (tli_bundle_vec.push-ref!
          (&mut multi.bundles)
          (TliMultiBundle
            bundle-arena
            owns-arena
            is-stdlib
            (string.copy (& package-name))
            (string.copy (& package-version))
            (string.copy (& package-root))
            (string.copy (& archive-path))
            spmd-callables
            directory
            (deref cfg-digest)
            (tli-hydrate-cfg-names cfgs)
            records
            record-decoded
            owned-bytes-cell
            false
            base-gid))
        (when
          is-stdlib
          (set! multi.has-stdlib-bundle true)
          (set! multi.stdlib-bundle-index bundle-index)))
      (TliMultiAttachResult.Ok bundle-index))))

(define (tli-multi-catalog-attach-bundle!
  [multi : (&mut TliMultiCatalog)]
  [bundle-arena : i64]
  [is-stdlib : bool]
  [package-name : String]
  [package-version : String]
  [package-root : String]
  [archive-path : String]
  [spmd-callables : tlci.TlciSpmdCallables]
  [directory : codec.TliDirectory]
  [cfg-digest : (& (Array u8 32))]
  [cfgs : sym_i64_env.SymI64Env]) : TliMultiAttachResult
  (let
    [count : i64 (array-length directory.entries)]
    [owned : i64
      (+
        directory.owned-bytes
        80
        (* count (+ 32 (comptime (size-of (type tli.TliModuleRecord))))))]
    (when
      (> owned codec.tli-max-owned-bytes)
      (return
        (TliMultiAttachResult.Err "TLI catalog exceeds the owned-byte limit")))
    (let
      [storage : (Tuple
        (__tl_dyn-array tli.TliModuleRecord)
        (__tl_dyn-array bool)
        (__tl_dyn-array i64))
        (in-arena
          (unsafe
            (arena.from-raw-handle bundle-arena))
          (tuple
            (__tl_make-array tli.TliModuleRecord count)
            (__tl_make-array bool count)
            (__tl_make-array owned)))]
      (tli-multi-catalog-attach-bundle-with-storage!
        multi
        bundle-arena
        true
        is-stdlib
        package-name
        package-version
        package-root
        archive-path
        spmd-callables
        directory
        cfg-digest
        cfgs
        (tuple-ref storage 0)
        (tuple-ref storage 1)
        (tuple-ref storage 2)))))

;; Attach a batch-cached bundle whose arena and decoded-record cache are owned
;; by the enclosing batch rather than this session's multi-catalog.
(define (tli-multi-catalog-attach-borrowed-bundle!
  [multi : (&mut TliMultiCatalog)]
  [bundle-arena : i64]
  [is-stdlib : bool]
  [package-name : String]
  [package-version : String]
  [package-root : String]
  [archive-path : String]
  [directory : codec.TliDirectory]
  [cfg-digest : (& (Array u8 32))]
  [cfgs : sym_i64_env.SymI64Env]
  [records : (__tl_dyn-array tli.TliModuleRecord)]
  [record-decoded : (__tl_dyn-array bool)]
  [owned-bytes-cell : (__tl_dyn-array i64)]) : TliMultiAttachResult
  (tli-multi-catalog-attach-bundle-with-storage!
    multi
    bundle-arena
    false
    is-stdlib
    package-name
    package-version
    package-root
    archive-path
    (tlci.tlci-spmd-callables-empty)
    directory
    cfg-digest
    cfgs
    records
    record-decoded
    owned-bytes-cell))

;; Attach stdlib with its already-probed records. The bundle can be owned by
;; this catalog or borrowed from the enclosing batch.
(define (tli-multi-catalog-attach-stdlib-bundle!
  [multi : (&mut TliMultiCatalog)]
  [bundle-arena : i64]
  [owns-arena : bool]
  [archive-path : String]
  [directory : codec.TliDirectory]
  [cfg-digest : (& (Array u8 32))]
  [cfgs : sym_i64_env.SymI64Env]
  [records : (__tl_dyn-array tli.TliModuleRecord)]
  [record-decoded : (__tl_dyn-array bool)]
  [owned-bytes-cell : (__tl_dyn-array i64)]) : TliMultiAttachResult
  (tli-multi-catalog-attach-bundle-with-storage!
    multi
    bundle-arena
    owns-arena
    true
    ""
    ""
    ""
    archive-path
    (tlci.tlci-spmd-callables-empty)
    directory
    cfg-digest
    cfgs
    records
    record-decoded
    owned-bytes-cell))

;; Owning bundle of `gid`, or `-1` when it names no attached module or that
;; bundle carries no `compact_ir` section.
(define (tli-multi-gid-bundle-index [multi : (& TliMultiCatalog)] [gid : i64]) : i64
  (if (or (< gid 0) (>= gid (tli_i64_vec.len (& multi.gid-bundle))))
    -1
    (let
      [b-idx : i64 (array-ref multi.gid-bundle.slots gid)]
      (if (=
        (bit-and
          (array-ref multi.bundles.slots b-idx).directory.flags
          tli.tli-has-compact-ir)
        0)
        -1
        b-idx))))

;; Decode `gid`'s `HAS_SPMD_EXPR` body from its owning bundle and cache it in
;; `facts`; the new entry slot, or `-1` when the bundle has no compact body.
(define (tli-multi-hydrate-spmd-inline-slot!
  [facts : (&mut TliHydratedFacts)]
  [multi : (& multi TliMultiCatalog)]
  [canonical-id : i64]
  [pools : ast.AstNodePoolContext]
  [expr-arena : i64]
  [rec-idx : i64]
  [fn-idx : i64]
  [ir-off : i64]
  [ir-len : i64]
  [ir-sha : (& (Array u8 32))]) : i64
  (let
    [b-idx : i64 (tli-multi-gid-bundle-index multi rec-idx)]
    (if (< b-idx 0)
      -1
      (match (codec.tli-decode-compact-body-at
        (& (array-ref multi.bundles.slots b-idx).directory)
        ir-off
        ir-len
        ir-sha)
        [(codec.TliCompactBodyResult.Ok body)
          (if (!= (bit-and body.kind tli.tli-compact-body-has-spmd-expr) 0)
            (let
              [local : i64 (array-ref multi.gid-local.slots rec-idx)]
              [fn-row
                (&
                  (array-ref
                    (array-ref
                      (array-ref multi.bundles.slots b-idx).records
                      local).functions
                    fn-idx))]
              [pcount : i64 (array-length fn-row.params)]
              [ast-params : ast.AstParamList
                (ast.ast-param-list-with-capacity pcount)]
              (for [pi (iterator.range 0 pcount)]
                (ast.ast-param-list-push
                  (&mut ast-params)
                  (ast.AstParam.Param
                    (tli-hydrate-name (& (array-ref fn-row.params pi).name))
                    (tli-hydrate-type (& (array-ref fn-row.params pi).ty))
                    (array-ref fn-row.params pi).is-mut)))
              (let
                [ret-ty : ast.AstType (tli-hydrate-type (& fn-row.return-type))]
                [body-id : i64
                  (in-arena
                    (unsafe
                      (arena.from-raw-handle expr-arena))
                    (tli-hydrate-spmd-expr pools (& body.spmd-expr)))]
                [inserted : i64
                  (spmd_inline_vec.len (& facts.spmd-inline-entries))]
                (spmd_inline_vec.push-ref!
                  (&mut facts.spmd-inline-entries)
                  (TliHydratedSpmdInline ast-params ret-ty body-id))
                (tli_i64_map.insert-ref!
                  (&mut facts.spmd-inline-slots)
                  canonical-id
                  inserted)
                inserted))
            -1)]
        [(codec.TliCompactBodyResult.Err _) -1]))))

(define (tli-multi-catalog-find-module
  [multi : (& TliMultiCatalog)]
  [module-name : (& str)]) : i64
  (tli_str_map.get-value-or
    (& multi.module-to-gid)
    (string.copy module-name)
    -1))

(define (tli-multi-catalog-has-module?
  [multi : (& TliMultiCatalog)]
  [module-name : (& str)]) : bool
  (>= (tli-multi-catalog-find-module multi module-name) 0))

;; Module names of the attached `--extra-tli` bundles: neither the stdlib nor a
;; package dependency.
(define (tli-multi-catalog-extra-module-names [multi : (& TliMultiCatalog)]) : tli_svec.Vec
  (let
    [out : tli_svec.Vec (tli_svec.new)]
    (for [b-idx (iterator.range 0 (tli_bundle_vec.len (& multi.bundles)))]
      (when
        (and
          (not (array-ref multi.bundles.slots b-idx).is-stdlib)
          (=
            (string.string-length
              (& (array-ref multi.bundles.slots b-idx).package-root))
            0))
        (for [local
          (iterator.range
            0
            (array-length
              (array-ref multi.bundles.slots b-idx).directory.entries))]
          (tli_svec.push-ref!
            (&mut out)
            (string.copy
              (&
                (array-ref
                  (array-ref multi.bundles.slots b-idx).directory.entries
                  local).name))))))
    out))

;; Names that the bundled MODULE-NAME imports; empty when it is not served.
(define (tli-multi-catalog-module-import-names
  [multi : (& TliMultiCatalog)]
  [module-name : (& str)]) : tli_svec.Vec
  (let
    [out : tli_svec.Vec (tli_svec.new)]
    [gid : i64 (tli-multi-catalog-find-module multi module-name)]
    (when
      (>= gid 0)
      (let
        [imports : (__tl_dyn-array tli.TliImport)
          (codec.tli-peek-record-imports-at
            (&
              (array-ref
                multi.bundles.slots
                (array-ref multi.gid-bundle.slots gid)).directory)
            (array-ref multi.gid-local.slots gid))]
        (for [i (iterator.range 0 (array-length imports))]
          (tli_svec.push-ref!
            (&mut out)
            (string.copy (& (array-ref imports i).module-name))))))
    out))

;; Stop serving MODULE-NAME: lookups miss it and a bundled module importing it
;; no longer hydrates.
(define (tli-multi-catalog-forget-module!
  [multi : (&mut TliMultiCatalog)]
  [module-name : (& str)]) : unit
  (let
    [_removed
      (tli_str_map.remove-ref!
        (&mut multi.module-to-gid)
        (string.copy module-name))]
    unit))

(define (tli-multi-catalog-module-name-at
  [multi : (& TliMultiCatalog)]
  [gid : i64]) : String
  (if (or (< gid 0) (>= gid (tli_i64_vec.len (& multi.gid-bundle))))
    ""
    (let
      [b-idx : i64 (array-ref multi.gid-bundle.slots gid)]
      [local : i64 (array-ref multi.gid-local.slots gid)]
      (string.copy
        (&
          (array-ref
            (array-ref multi.bundles.slots b-idx).directory.entries
            local).name)))))

(define (tli-multi-catalog-module-sha256
  [multi : (& TliMultiCatalog)]
  [module-name : (& str)]) : TliOptionalDigest
  (let
    [gid : i64 (tli-multi-catalog-find-module multi module-name)]
    (if (< gid 0)
      (TliOptionalDigest.None)
      (let
        [b-idx : i64 (array-ref multi.gid-bundle.slots gid)]
        [local : i64 (array-ref multi.gid-local.slots gid)]
        (TliOptionalDigest.Some
          (array-ref
            (array-ref multi.bundles.slots b-idx).directory.entries
            local).module-sha256)))))

(define (tli-multi-catalog-find-package-bundle
  [multi : (& TliMultiCatalog)]
  [package-root : (& str)]) : i64
  (let
    [count : i64 (tli_bundle_vec.len (& multi.bundles))]
    (for [i (iterator.range 0 count)]
      (when
        (and
          (not (array-ref multi.bundles.slots i).is-stdlib)
          (string.eq
            (& (array-ref multi.bundles.slots i).package-root)
            package-root))
        (return i)))
    -1))

(define (tli-multi-catalog-has-package-root?
  [multi : (& TliMultiCatalog)]
  [package-root : (& str)]) : bool
  (>= (tli-multi-catalog-find-package-bundle multi package-root) 0))

(define (tli-multi-catalog-find-package-gids
  [multi : (& TliMultiCatalog)]
  [package-root : (& str)]
  [owned-path : (& str)]
  [candidate-module : (& str)]) : (__tl_dyn-array i64)
  (let
    [b-idx : i64 (tli-multi-catalog-find-package-bundle multi package-root)]
    (when (< b-idx 0) (return (__tl_make-array i64 0)))
    (let
      [count : i64
        (array-length (array-ref multi.bundles.slots b-idx).directory.entries)]
      [base-gid : i64 (array-ref multi.bundles.slots b-idx).base-gid]
      [cand-local : i64
        (if (> (string.string-length candidate-module) 0)
          (tli-catalog-find
            (& (array-ref multi.bundles.slots b-idx).directory)
            candidate-module)
          -1)]
      [cand-matches : bool false]
      [matches : tli_i64_vec.Vec (tli_i64_vec.new)]
      (when
        (>= cand-local 0)
        (let
          [sp : String
            (codec.tli-peek-record-source-path-at
              (& (array-ref multi.bundles.slots b-idx).directory)
              cand-local)]
          (when
            (or
              (= (string.string-length owned-path) 0)
              (string.eq (& sp) owned-path))
            (set! cand-matches true)
            (tli_i64_vec.push-ref! (&mut matches) (+ base-gid cand-local)))))
      (when
        (> (string.string-length owned-path) 0)
        (for [local (iterator.range 0 count)]
          (when
            (or (not cand-matches) (!= local cand-local))
            (let
              [sp : String
                (codec.tli-peek-record-source-path-at
                  (& (array-ref multi.bundles.slots b-idx).directory)
                  local)]
              (when
                (string.eq (& sp) owned-path)
                (tli_i64_vec.push-ref! (&mut matches) (+ base-gid local)))))))
      (let
        [n : i64 (tli_i64_vec.len (& matches))]
        [out : (__tl_dyn-array i64) (__tl_make-array i64 n)]
        (for [i (iterator.range 0 n)]
          (set! (array-ref out i) (array-ref matches.slots i)))
        out))))

(define (tli-multi-push-pending-source-stdlib!
  [multi : (&mut TliMultiCatalog)]
  [module-name : (& str)]) : unit
  (let
    [count : i64 (tli_svec.len (& multi.pending-source-stdlib))]
    (for [i (iterator.range 0 count)]
      (when
        (string.eq
          (& (array-ref multi.pending-source-stdlib.slots i))
          module-name)
        (return unit)))
    (in-arena
      (unsafe
        (arena.from-raw-handle multi.root-arena))
      (tli_svec.push-ref!
        (&mut multi.pending-source-stdlib)
        (string.copy module-name)))))

(define (tli-multi-catalog-hydrate-gid!
  [multi : (&mut TliMultiCatalog)]
  [root-gid : i64]) : TliHydrateResult
  (when
    multi.failed
    (return
      (Err
        (tli.TliDecodeFailure
          (tli.TliDecodeError.UnknownTag)
          0
          "TLI catalog has a previously rejected record"))))
  (when
    (or (< root-gid 0) (>= root-gid (tli_i64_vec.len (& multi.states))))
    (return
      (Err
        (tli.TliDecodeFailure
          (tli.TliDecodeError.UnknownTag)
          0
          "TLI module is missing from the directory"))))
  (when (>= (array-ref multi.states.slots root-gid) 2) (return (Ok root-gid)))
  (let
    [stack : tli_i64_vec.Vec (tli_i64_vec.new)]
    [next-edge : tli_i64_vec.Vec (tli_i64_vec.new)]
    [depth : i64 1]
    (tli_i64_vec.push-ref! (&mut stack) root-gid)
    (tli_i64_vec.push-ref! (&mut next-edge) 0)
    (while (> depth 0)
      (let
        [top : i64 (- depth 1)]
        [gid : i64 (array-ref stack.slots top)]
        [b-idx : i64 (array-ref multi.gid-bundle.slots gid)]
        [local : i64 (array-ref multi.gid-local.slots gid)]
        [offset : i64
          (array-ref
            (array-ref multi.bundles.slots b-idx).directory.entries
            local).record-offset]
        (when
          (= (array-ref multi.states.slots gid) 0)
          (if (array-ref
            (array-ref multi.bundles.slots b-idx).record-decoded
            local)
            (begin
              ;; Extra bundles can share decoded records across different
              ;; job cfgs. The fingerprint belongs to the current catalog.
              (unless
                (codec.tli-digest-eq?
                  (&
                    (array-ref
                      (array-ref multi.bundles.slots b-idx).records
                      local).cfg-fingerprint-sha256)
                  (& (array-ref multi.bundles.slots b-idx).cfg-digest))
                (return
                  (tli-catalog-fail!
                    (&mut multi.failed)
                    (tli.TliDecodeError.CfgFingerprintMismatch)
                    (+ offset 40)
                    "TLI configuration fingerprint mismatch")))
              (set! (array-ref multi.states.slots gid) 1)
              (set! (array-ref next-edge.slots top) 0))
            (let
              [b-arena : i64 (array-ref multi.bundles.slots b-idx).arena]
              [cur-owned : i64
                (array-ref
                  (array-ref multi.bundles.slots b-idx).owned-bytes-cell
                  0)]
              [decoded : codec.TliBudgetedModuleResult
                (in-arena
                  (unsafe
                    (arena.from-raw-handle b-arena))
                  (codec.tli-decode-record-at
                    (& (array-ref multi.bundles.slots b-idx).directory)
                    local
                    cur-owned))]
              (match decoded
                [(Err failure)
                  (set! multi.failed true)
                  (return (Err failure))]
                [(Ok record used)
                  (unless
                    (codec.tli-digest-eq?
                      (& record.cfg-fingerprint-sha256)
                      (& (array-ref multi.bundles.slots b-idx).cfg-digest))
                    (return
                      (tli-catalog-fail!
                        (&mut multi.failed)
                        (tli.TliDecodeError.CfgFingerprintMismatch)
                        (+ offset 40)
                        "TLI configuration fingerprint mismatch")))
                  (set!
                    (array-ref
                      (array-ref multi.bundles.slots b-idx).records
                      local)
                    record)
                  (set!
                    (array-ref
                      (array-ref multi.bundles.slots b-idx).record-decoded
                      local)
                    true)
                  (set!
                    (array-ref
                      (array-ref multi.bundles.slots b-idx).owned-bytes-cell
                      0)
                    used)
                  (set! (array-ref multi.states.slots gid) 1)
                  (set! (array-ref next-edge.slots top) 0)]))))
        (let
          [next : i64 (array-ref next-edge.slots top)]
          [imp-count : i64
            (array-length
              (array-ref (array-ref multi.bundles.slots b-idx).records local).imports)]
          (if (= next imp-count)
            (begin
              (set! (array-ref multi.states.slots gid) 2)
              (set! (array-ref multi.bundles.slots b-idx).hydrated-any true)
              (in-arena
                (unsafe
                  (arena.from-raw-handle multi.root-arena))
                (tli_i64_vec.push-ref! (&mut multi.startup-order) gid))
              (-= depth 1))
            (let
              [src-is-stdlib : bool
                (array-ref multi.bundles.slots b-idx).is-stdlib]
              [imp-name : String
                (string.copy
                  (&
                    (array-ref
                      (array-ref
                        (array-ref multi.bundles.slots b-idx).records
                        local).imports
                      next).module-name))]
              [imp-sha : (Array u8 32)
                (array-ref
                  (array-ref
                    (array-ref multi.bundles.slots b-idx).records
                    local).imports
                  next).interface-sha256]
              [dep-gid : i64 (tli-multi-catalog-find-module multi (& imp-name))]
              (if (< dep-gid 0)
                (if (and
                  (not src-is-stdlib)
                  (tli-hydrate-string-starts-with? (& imp-name) "stdlib.")
                  (or
                    (not multi.has-stdlib-bundle)
                    (tli-hydrate-digest-zero? (& imp-sha))))
                  (begin
                    (tli-multi-push-pending-source-stdlib! multi (& imp-name))
                    (+= (array-ref next-edge.slots top) 1))
                  (return
                    (tli-catalog-fail!
                      (&mut multi.failed)
                      (tli.TliDecodeError.UnknownTag)
                      offset
                      "TLI import is missing from the directory")))
                (let
                  [dst-b-idx : i64 (array-ref multi.gid-bundle.slots dep-gid)]
                  [dst-local : i64 (array-ref multi.gid-local.slots dep-gid)]
                  [dst-is-stdlib : bool
                    (array-ref multi.bundles.slots dst-b-idx).is-stdlib]
                  [digest-ok : bool
                    (or
                      (codec.tli-digest-eq?
                        (& imp-sha)
                        (&
                          (array-ref
                            (array-ref multi.bundles.slots dst-b-idx).directory.entries
                            dst-local).module-sha256))
                      (and
                        (not src-is-stdlib)
                        dst-is-stdlib
                        (tli-hydrate-digest-zero? (& imp-sha))))]
                  (unless
                    digest-ok
                    (return
                      (tli-catalog-fail!
                        (&mut multi.failed)
                        (tli.TliDecodeError.DigestMismatch)
                        offset
                        "TLI import SHA-256 mismatch")))
                  (+= (array-ref next-edge.slots top) 1)
                  (match (array-ref multi.states.slots dep-gid)
                    [0
                      (if (< depth (tli_i64_vec.len (& stack)))
                        (begin
                          (set! (array-ref stack.slots depth) dep-gid)
                          (set! (array-ref next-edge.slots depth) 0))
                        (begin
                          (tli_i64_vec.push-ref! (&mut stack) dep-gid)
                          (tli_i64_vec.push-ref! (&mut next-edge) 0)))
                      (+= depth 1)]
                    [1
                      (return
                        (tli-catalog-fail!
                          (&mut multi.failed)
                          (tli.TliDecodeError.UnknownTag)
                          offset
                          "TLI import cycle"))]
                    [_ unit]))))))))
    (Ok root-gid)))

(define (tli-facts-catalog [facts : (& facts TliHydratedFacts)]) : TliMultiCatalog
  (unsafe
    (ptr-read (int->ptr (cast facts.catalog-ptr : u64) : (Ptr TliMultiCatalog)))))

(define (tli-deferred-unsafe?
  [facts : (& facts TliHydratedFacts)]
  [entry : TliDeferredFn]) : bool
  (!=
    (bit-and (array-ref facts.fn-summaries.slots entry.slot).effect-flags 1)
    0))

;; All members of the admitted closure are available here. A later source
;; import, template or open edge would need the full declarations during load.
(define (tli-multi-closed-imports? [multi : (& multi TliMultiCatalog)]) : bool
  (unless
    (and
      (= multi.bundles.len 1)
      multi.has-stdlib-bundle
      (= multi.pending-source-stdlib.len 0)
      (not
        (codec.tli-directory-verifies-records?
          (& (array-ref multi.bundles.slots 0).directory))))
    (return false))
  (for [pos (iterator.range multi.projected-cursor multi.startup-order.len)]
    (let
      [gid : i64 (array-ref multi.startup-order.slots pos)]
      [local : i64 (array-ref multi.gid-local.slots gid)]
      [record (& (array-ref (array-ref multi.bundles.slots 0).records local))]
      (when
        (!= (bit-and record.flags tli.tli-module-has-templates) 0)
        (return false))
      (for [i (iterator.range 0 (array-length record.imports))]
        (let
          [kind : i64 (array-ref record.imports i).kind]
          (when (or (= kind 1) (= kind 2)) (return false))))))
  true)

;; Only plain TypeLisp functions without foreign linkage or SPMD metadata
;; enter this index. Construct the declaration in the caller's current pool.
(define (tli-deferred-extern
  [multi : (& multi TliMultiCatalog)]
  [facts : (& facts TliHydratedFacts)]
  [entry : TliDeferredFn]) : ast.AstDecl
  (let
    [summary (& (array-ref facts.fn-summaries.slots entry.slot))]
    [local : i64 (array-ref multi.gid-local.slots summary.record-index)]
    [fn-index : i64 summary.fn-index]
    [row
      (&
        (array-ref
          (array-ref (array-ref multi.bundles.slots 0).records local).functions
          fn-index))]
    [flags : i64 summary.effect-flags]
    [params : ast.AstTypeList
      (ast.ast-type-list-with-capacity (array-length row.params))]
    (for [k (iterator.range 0 (array-length row.params))]
      (ast.ast-type-list-push
        (&mut params)
        (tli-hydrate-type-id (& (array-ref row.params k).ty))))
    (ast.AstDecl.Extern
      (tli-hydrate-fn-meta flags)
      entry.name
      (ast.AstExternKind.Function)
      (box
        (ast.AstExternMetadata.Metadata
          (ast.AstExternAbi.TypeLisp)
          (intern.intern-id-from-renderable summary.link-symbol-id)
          (tli-hydrate-link-inputs (& row.extern-link-inputs))
          (ast.ast-extern-metadata-flags
            false
            (= entry.name summary.link-symbol-id))
          (ast.AstImportedSpmdMetadata.No)))
      (ast.AstType.Func
        (ast.ty-node-list-intern (& params.slots) params.len)
        (tli-hydrate-type-id (& row.return-type))))))

(define (tli-multi-project-gids-closure!
  [multi : (&mut TliMultiCatalog)]
  [facts : (&mut TliHydratedFacts)]
  [gids : (& (__tl_dyn-array i64))]
  [seen : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]) : TliProjectClosureResult
  (for [i (iterator.range 0 (array-length (deref gids)))]
    (match (tli-multi-catalog-hydrate-gid! multi (array-ref (deref gids) i))
      [(Err failure) (return (Err failure))]
      [(Ok _) unit]))
  (let
    [decls : ast.AstDeclList (ast.ast-decl-list-new)]
    [paths : ast.AstDeclPathList (ast.ast-decl-path-list-new)]
    [modules : ast.AstDeclModuleList (ast.ast-decl-module-list-new)]
    [out-seen : sym_i64_env.SymI64Env seen]
    [dummy-body-id : i64 -1]
    [ready-count : i64 (tli_i64_vec.len (& multi.startup-order))]
    [defer : bool
      (and
        (= (array-length (deref gids)) 1)
        (= facts.projection-root (array-ref (deref gids) 0))
        (tli-multi-closed-imports? multi))]
    (for [pos (iterator.range multi.projected-cursor ready-count)]
      (let
        [gid : i64 (array-ref multi.startup-order.slots pos)]
        (when
          (= (array-ref multi.states.slots gid) 2)
          (set! (array-ref multi.states.slots gid) 3)
          (+= facts.hydrated-module-count 1)
          (let
            [b-idx : i64 (array-ref multi.gid-bundle.slots gid)]
            [local : i64 (array-ref multi.gid-local.slots gid)]
            (set! (array-ref multi.bundles.slots b-idx).hydrated-any true)
            (let
              [mod-id : i64
                (tli-hydrate-name
                  (&
                    (array-ref
                      (array-ref multi.bundles.slots b-idx).records
                      local).name))]
              [phys-path : String
                (tli-hydrate-physical-path
                  (array-ref multi.bundles.slots b-idx).is-stdlib
                  (& (array-ref multi.bundles.slots b-idx).package-name)
                  (& (array-ref multi.bundles.slots b-idx).package-root)
                  (&
                    (array-ref
                      (array-ref multi.bundles.slots b-idx).records
                      local).source-path))]
              [prov-id : i64 (tli-hydrate-name (& phys-path))]
              (when
                (and
                  (< dummy-body-id 0)
                  (>
                    (array-length
                      (array-ref
                        (array-ref multi.bundles.slots b-idx).records
                        local).macros)
                    0))
                (set!
                  dummy-body-id
                  (ast.ast-node-pool-context-expr-push
                    pools
                    (ast.AstExpr.Literal (ast.AstLiteral.Unit)))))
              (tli-hydrate-project-record-with-context!
                facts
                pools
                dummy-body-id
                (&mut decls)
                (&mut paths)
                (&mut modules)
                (&
                  (array-ref
                    (array-ref multi.bundles.slots b-idx).records
                    local))
                gid
                defer
                (array-ref multi.bundles.slots b-idx).is-stdlib
                (& (array-ref multi.bundles.slots b-idx).package-name)
                (& (array-ref multi.bundles.slots b-idx).package-version)
                (& (array-ref multi.bundles.slots b-idx).package-root)
                (& (array-ref multi.bundles.slots b-idx).spmd-callables)
                (& (array-ref multi.bundles.slots b-idx).cfg-names))
              (when
                (!=
                  (bit-and
                    (array-ref
                      (array-ref multi.bundles.slots b-idx).records
                      local).flags
                    tli.tli-module-has-templates)
                  0)
                (match (tli-template-decode
                  (&
                    (array-ref
                      (array-ref multi.bundles.slots b-idx).records
                      local))
                  (& (array-ref multi.bundles.slots b-idx).package-name)
                  (&
                    (array-ref multi.bundles.slots b-idx).directory.compiler-build)
                  pools)
                  [(Err kind message)
                    (set! multi.failed true)
                    (return
                      (Err
                        (tli.TliDecodeFailure
                          kind
                          (array-ref
                            (array-ref multi.bundles.slots b-idx).directory.entries
                            local).record-offset
                          message)))]
                  [(Ok templates)
                    (for [index
                      (iterator.range 0 (ast.ast-decl-list-len (& templates)))]
                      (tli-hydrate-push-decl!
                        (&mut decls)
                        (&mut paths)
                        (&mut modules)
                        (ast.ast-decl-list-ref (& templates) index)
                        (& phys-path)
                        mod-id
                        prov-id))]))
              (set! out-seen (sym_i64_env.sym-i64-bind-id out-seen prov-id 1))
              (set!
                out-seen
                (sym_i64_env.sym-i64-bind-id out-seen mod-id prov-id)))))))
    (set! multi.projected-cursor ready-count)
    (Ok decls paths modules out-seen)))

(define (tli-multi-project-module-closure!
  [multi : (&mut TliMultiCatalog)]
  [facts : (&mut TliHydratedFacts)]
  [module-name : (& str)]
  [seen : sym_i64_env.SymI64Env]
  [pools : ast.AstNodePoolContext]) : TliProjectClosureResult
  (let
    [gid : i64 (tli-multi-catalog-find-module multi module-name)]
    (if (< gid 0)
      (Err
        (tli.TliDecodeFailure
          (tli.TliDecodeError.UnknownTag)
          0
          "TLI module is missing from the directory"))
      (let
        [gids : (__tl_dyn-array i64) (__tl_make-array gid)]
        (tli-multi-project-gids-closure! multi facts (& gids) seen pools)))))

(define (tli-multi-startup-archive-symbols [multi : (& TliMultiCatalog)]) : (__tl_dyn-array
    String)
  (when multi.failed (return (__tl_make-array String 0)))
  (let
    [ready-count : i64 (tli_i64_vec.len (& multi.startup-order))]
    [count : i64 0]
    (for [pos (iterator.range 0 ready-count)]
      (let
        [gid : i64 (array-ref multi.startup-order.slots pos)]
        [b-idx : i64 (array-ref multi.gid-bundle.slots gid)]
        [local : i64 (array-ref multi.gid-local.slots gid)]
        (+=
          count
          (array-length
            (array-ref (array-ref multi.bundles.slots b-idx).records local).global-inits))))
    (let
      [symbols : (__tl_dyn-array String) (__tl_make-array String count)]
      [next : i64 0]
      (for [pos (iterator.range 0 ready-count)]
        (let
          [gid : i64 (array-ref multi.startup-order.slots pos)]
          [b-idx : i64 (array-ref multi.gid-bundle.slots gid)]
          [local : i64 (array-ref multi.gid-local.slots gid)]
          [init-count : i64
            (array-length
              (array-ref (array-ref multi.bundles.slots b-idx).records local).global-inits)]
          (for [index (iterator.range 0 init-count)]
            (set!
              (array-ref symbols next)
              (tli-hydrate-archive-user-symbol
                (&
                  (array-ref
                    (array-ref
                      (array-ref multi.bundles.slots b-idx).records
                      local).global-inits
                    index))))
            (+= next 1))))
      symbols)))

;; Reverse topological order of hydrated package archives, followed by the
;; stdlib archive last (single-pass linker order: consumer -> dep -> stdlib).
(define (tli-multi-hydrated-archive-paths [multi : (& TliMultiCatalog)]) : (__tl_dyn-array
    String)
  (when multi.failed (return (__tl_make-array String 0)))
  (let
    [bcount : i64 (tli_bundle_vec.len (& multi.bundles))]
    [out : tli_svec.Vec (tli_svec.new)]
    [idx : i64 (- bcount 1)]
    (while (>= idx 0)
      (when
        (and
          (not (array-ref multi.bundles.slots idx).is-stdlib)
          (array-ref multi.bundles.slots idx).hydrated-any
          (>
            (string.string-length
              (& (array-ref multi.bundles.slots idx).archive-path))
            0))
        (tli_svec.push-ref!
          (&mut out)
          (string.copy (& (array-ref multi.bundles.slots idx).archive-path))))
      (-= idx 1))
    (when
      (and multi.has-stdlib-bundle (>= multi.stdlib-bundle-index 0))
      (when
        (and
          (array-ref multi.bundles.slots multi.stdlib-bundle-index).hydrated-any
          (>
            (string.string-length
              (&
                (array-ref multi.bundles.slots multi.stdlib-bundle-index).archive-path))
            0))
        (tli_svec.push-ref!
          (&mut out)
          (string.copy
            (&
              (array-ref multi.bundles.slots multi.stdlib-bundle-index).archive-path)))))
    (let
      [n : i64 (tli_svec.len (& out))]
      [arr : (__tl_dyn-array String) (__tl_make-array String n)]
      (for [i (iterator.range 0 n)]
        (set! (array-ref arr i) (string.copy (& (array-ref out.slots i)))))
      arr)))

(define (tli-multi-take-pending-source-stdlib! [multi : (&mut TliMultiCatalog)]) : (__tl_dyn-array
    String)
  (let
    [n : i64 (tli_svec.len (& multi.pending-source-stdlib))]
    [out : (__tl_dyn-array String) (__tl_make-array String n)]
    (for [i (iterator.range 0 n)]
      (set!
        (array-ref out i)
        (string.copy (& (array-ref multi.pending-source-stdlib.slots i)))))
    (set! multi.pending-source-stdlib.len 0)
    out))

(define (tli-multi-bundle-count [multi : (& TliMultiCatalog)]) : i64
  (tli_bundle_vec.len (& multi.bundles)))

;; The sysroot stdlib bundle supplied a hydrated module, so its archive (which
;; references the native runtime) joins the link.
(define (tli-multi-stdlib-hydrated? [multi : (& TliMultiCatalog)]) : bool
  (and
    multi.has-stdlib-bundle
    (>= multi.stdlib-bundle-index 0)
    (array-ref multi.bundles.slots multi.stdlib-bundle-index).hydrated-any))

(define (tli-multi-hydrated-package-bundle-count [multi : (& TliMultiCatalog)]) : i64
  (let
    [bcount : i64 (tli_bundle_vec.len (& multi.bundles))]
    [count : i64 0]
    (for [i (iterator.range 0 bcount)]
      (when
        (and
          (not (array-ref multi.bundles.slots i).is-stdlib)
          (array-ref multi.bundles.slots i).hydrated-any)
        (+= count 1)))
    count))

(define (tli-multi-catalog-arenas [multi : (& TliMultiCatalog)]) : (__tl_dyn-array
    i64)
  (let
    [bcount : i64 (tli_bundle_vec.len (& multi.bundles))]
    [out : (__tl_dyn-array i64) (__tl_make-array i64 (+ bcount 1))]
    (set! (array-ref out 0) multi.root-arena)
    (for [i (iterator.range 0 bcount)]
      (set!
        (array-ref out (+ i 1))
        (if (array-ref multi.bundles.slots i).owns-arena
          (array-ref multi.bundles.slots i).arena
          0)))
    out))

(define (tli-multi-catalog-release! [multi : (& TliMultiCatalog)]) : unit
  (let
    [root-arena : i64 multi.root-arena]
    [bcount : i64 (tli_bundle_vec.len (& multi.bundles))]
    [bundle-arenas : (__tl_dyn-array i64) (__tl_make-array i64 bcount)]
    (for [i (iterator.range 0 bcount)]
      (set!
        (array-ref bundle-arenas i)
        (if (array-ref multi.bundles.slots i).owns-arena
          (array-ref multi.bundles.slots i).arena
          0)))
    (for [i (iterator.range 0 bcount)]
      (let
        [ba : i64 (array-ref bundle-arenas i)]
        (when
          (and (> ba 0) (!= ba root-arena))
          (unsafe
            ;; lint-allow: raw-arena-op -- releases job-owned bundle arena deterministically.
            (arena.tl_arena_destroy ba)))))
    (when
      (> root-arena 0)
      (unsafe
        ;; lint-allow: raw-arena-op -- releases job-owned multi-catalog root arena deterministically.
        (arena.tl_arena_destroy root-arena)))))