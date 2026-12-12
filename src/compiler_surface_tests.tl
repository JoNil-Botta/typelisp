;; compiler_surface_tests.tl - round-trip, rejection and hydration self-tests
;; for the frontend surface codecs (compiler_surface_identity, _ast, _facts
;; and _hydrate), kept out of the production modules. Built only with
;; `--cfg compiler-surface-selftest --cfg compiler-surface-producer` by
;; tools/compiler-surface-ast-smoke.tl, which scripts/verify-embedded-stdlib-tlci.sh
;; runs.
(cfg compiler-surface-selftest (import stdlib.iterator))
(cfg compiler-surface-selftest (import stdlib.arena))
(cfg compiler-surface-selftest (import compiler_ast_types as ast))
(cfg compiler-surface-selftest (import stdlib.byte_buf_core))
(cfg compiler-surface-selftest (import stdlib.byte_reader))
(cfg compiler-surface-selftest (import stdlib.string))
(cfg compiler-surface-selftest (import compiler_intern as ci))
(cfg compiler-surface-selftest (import compiler_builtin_ids as cbi))
(cfg compiler-surface-selftest (import compiler_intern_state as cis))
(cfg
  compiler-surface-selftest
  (import compiler_surface_ast_codec_core as codec))
(cfg compiler-surface-selftest (import compiler_owned_view as owned_view))
(cfg compiler-surface-selftest (import compiler_surface_ast as surface_ast))
(cfg compiler-surface-selftest (import compiler_surface_ast_expr as expr_codec))
(cfg compiler-surface-selftest (import compiler_surface_facts as surface_facts))
(cfg compiler-surface-selftest (import stdlib.str_cat_runtime as str_cat))
(cfg
  compiler-surface-selftest
  (import compiler_surface_hydrate as surface_hydrate))
(cfg
  compiler-surface-selftest
  (import compiler_surface_identity as surface_identity))
(cfg compiler-surface-selftest (import sym_i64_env))
(cfg compiler-surface-selftest (import tlci_core as tlci))

(cfg
  compiler-surface-selftest
  (defmacro (surface-tests-shared-view [place : Expr]) : Expr
    `(unsafe
      (ptr-read (ptr-addr-of ,place)))))

(cfg
  compiler-surface-selftest
  (define (surface-identity-test-macro-global-id
    [session : cis.InternStructuralSessionHandle]
    [module-id : i64]
    [source-name-id : i64]
    [legacy : bool]) : i64
    (cis.intern-macro-global-identity-raw
      (cis.intern-structural-session-macro-global-identity
        session
        (if legacy
          Legacy
          Context)
        module-id
        source-name-id))))

(cfg
  compiler-surface-selftest
  (define (surface-identity-test-macro-global-reflected-id
    [session : cis.InternStructuralSessionHandle]
    [source-name-id : i64]) : i64
    (surface-identity-test-macro-global-reflected-id-role
      session
      cis.InternMacroGlobalRole.Reflected
      source-name-id)))

(cfg
  compiler-surface-selftest
  (define (surface-identity-test-macro-global-reflected-id-role
    [session : cis.InternStructuralSessionHandle]
    [role : cis.InternMacroGlobalRole]
    [source-name-id : i64]) : i64
    (cis.intern-macro-global-identity-raw
      (cis.intern-structural-session-macro-global-identity
        session
        role
        0
        source-name-id))))

(cfg
  compiler-surface-selftest
  (define (surface-identity-test-macro-local-id
    [session : cis.InternStructuralSessionHandle]
    [module-id : i64]
    [macro-name-id : i64]
    [depth : i64]
    [source-name-id : i64]) : i64
    (let
      [definition : cis.InternMacroDefinitionIdentity
        (cis.intern-structural-session-macro-definition-identity
          session
          module-id
          macro-name-id)]
      (cis.intern-macro-local-identity-raw
        (cis.intern-structural-session-macro-local-identity
          session
          definition
          depth
          source-name-id)))))

(cfg
  compiler-surface-selftest
  (define (surface-identity-test-copy-bytes [bytes : (__tl_dyn-array u8)]) : (__tl_dyn-array
      u8)
    (let
      [out : (__tl_dyn-array u8) (__tl_make-array u8 (array-length bytes))]
      (for [index (iterator.range 0 (array-length bytes))]
        (set! (array-ref out index) (array-ref bytes index)))
      out)))

(cfg
  compiler-surface-selftest
  (define (surface-identity-test-key) : surface_identity.SurfaceIdentityKey
    (let
      [modules : (__tl_dyn-array String) (__tl_make-array String 2)]
      (set! (array-ref modules 0) "pkg/a.tl")
      (set! (array-ref modules 1) "pkg/b.tl")
      (surface_identity.SurfaceIdentityKey
        "pkg"
        modules
        "source-hash"
        "compiler-build"
        "host"))))

(cfg
  compiler-surface-selftest
  (define (surface-identity-remap-test-ok?
    [hydration : surface_identity.SurfaceIdentityHydration]
    [source-count : i64]
    [generated-count : i64]) : bool
    (let
      [remap : (__tl_dyn-array i64) hydration.remap]
      (and
        (= (array-length remap) (+ source-count generated-count))
        (= generated-count 4)
        (surface_identity.surface-identity-string-eq?
          (ci.intern-str (array-ref remap 0))
          "alpha")
        (surface_identity.surface-identity-string-eq?
          (ci.intern-str (array-ref remap 1))
          "module")
        (surface_identity.surface-identity-string-eq?
          (ci.intern-str (array-ref remap 2))
          "base")
        (ci.intern-qualified? (array-ref remap (+ source-count 1)))
        (ci.intern-dotted? (array-ref remap (+ source-count 2)))
        (ci.intern-generated-canonical-id? (array-ref remap (+ source-count 3)))))))

(cfg
  compiler-surface-selftest
  (define (surface-identity-tests-ok?) : bool
    (let
      [_reset : unit (ci.intern-reset!)]
      [alpha : i64 (ci.intern "alpha")]
      [module-id : i64 (ci.intern "module")]
      [base-id : i64 (ci.intern "base")]
      [root-module-id : i64 (ci.intern "root/module")]
      [dotted-source : i64 (ci.intern "base.Item")]
      [_opaque : i64 (ci.intern-generated-name "opaque/local")]
      [_qualified : i64
        (ci.intern-generated-qualified-name "module/base" module-id base-id)]
      [_dotted : i64
        (ci.intern-generated-dotted-name
          "base.Item.Next"
          base-id
          dotted-source
          (ci.intern-dotted-tail-id dotted-source))]
      [_canonical : i64 (ci.intern-generated-canonical-name "canonical")]
      [key : surface_identity.SurfaceIdentityKey (surface-identity-test-key)]
      [payload : surface_identity.SurfaceIdentityPayload
        (surface_identity.surface-identity-capture
          (surface-tests-shared-view key))]
      [source-count : i64 (array-length payload.source-names)]
      [identity-count : i64 (+ source-count (array-length payload.generated))]
      [intern-state : ci.InternCompatState
        (ci.intern-compat-state-capture-active)]
      [session : cis.InternStructuralSessionHandle
        (cis.intern-structural-session-handle-from-source-names
          (ci.intern-source-name-session-handle-from-state intern-state))]
      [pair-id : i64 (ci.intern-composite-pair-id module-id base-id)]
      [triple-id : i64 (ci.intern-composite-triple-id module-id base-id alpha)]
      [template-id : i64
        (cis.intern-template-source-identity-raw
          (cis.intern-structural-session-template-source-identity session alpha))]
      [fresh-local-id : i64
        (cis.intern-fresh-local-identity-raw
          (cis.intern-structural-session-fresh-local-identity session 7 alpha))]
      [macro-global-id : i64
        (surface-identity-test-macro-global-id session module-id alpha false)]
      [macro-global-reflected-id : i64
        (surface-identity-test-macro-global-reflected-id session alpha)]
      [macro-global-root-id : i64
        (surface-identity-test-macro-global-id
          session
          root-module-id
          base-id
          true)]
      [macro-local-id : i64
        (surface-identity-test-macro-local-id
          session
          module-id
          base-id
          1536
          alpha)]
      [portable-pair : i64
        (surface_identity.surface-identity-portable-id
          session
          pair-id
          source-count
          identity-count)]
      [portable-triple : i64
        (surface_identity.surface-identity-portable-id
          session
          triple-id
          source-count
          identity-count)]
      [portable-template : i64
        (surface_identity.surface-identity-portable-id
          session
          template-id
          source-count
          identity-count)]
      [portable-fresh-local : i64
        (surface_identity.surface-identity-portable-id
          session
          fresh-local-id
          source-count
          identity-count)]
      [portable-macro-global : i64
        (surface_identity.surface-identity-portable-id
          session
          macro-global-id
          source-count
          identity-count)]
      [portable-macro-global-reflected : i64
        (surface_identity.surface-identity-portable-id
          session
          macro-global-reflected-id
          source-count
          identity-count)]
      [portable-macro-global-declaration : i64
        (surface_identity.surface-identity-portable-id
          session
          (surface-identity-test-macro-global-reflected-id-role
            session
            cis.InternMacroGlobalRole.ReflectedDeclaration
            alpha)
          source-count
          identity-count)]
      [portable-macro-global-context-alpha : i64
        (surface_identity.surface-identity-portable-id
          session
          (surface-identity-test-macro-global-id session 0 alpha false)
          source-count
          identity-count)]
      [portable-macro-global-root : i64
        (surface_identity.surface-identity-portable-id
          session
          macro-global-root-id
          source-count
          identity-count)]
      [portable-macro-local : i64
        (surface_identity.surface-identity-portable-id
          session
          macro-local-id
          source-count
          identity-count)]
      (if (not (= alpha 0))
        false
        (match (surface_identity.surface-identity-encode (& payload))
          [(Err _) false]
          [(Ok bytes)
            (let
              [copy : (__tl_dyn-array u8)
                (surface-identity-test-copy-bytes
                  (surface-tests-shared-view bytes))]
              (ci.intern-reset!)
              (let
                [unrelated : i64 (ci.intern "unrelated")]
                (match (surface_identity.surface-identity-hydrate (& bytes) key)
                  [(or (Err _) (KeyMismatch _)) false]
                  [(Ok hydration)
                    (let
                      [remap : (__tl_dyn-array i64)
                        (surface-tests-shared-view hydration.remap)]
                      [mapped-module : i64 (array-ref remap 1)]
                      [mapped-base : i64 (array-ref remap 2)]
                      [mapped-alpha : i64 (array-ref remap 0)]
                      [mapped-root-module : i64 (array-ref remap 3)]
                      [hydrated-intern-state : ci.InternCompatState
                        (ci.intern-compat-state-capture-active)]
                      [hydrated-session : cis.InternStructuralSessionHandle
                        (cis.intern-structural-session-handle-from-source-names
                          (ci.intern-source-name-session-handle-from-state
                            hydrated-intern-state))]
                      (and
                        (= unrelated 0)
                        (surface-identity-remap-test-ok?
                          hydration
                          source-count
                          (array-length payload.generated))
                        (=
                          (surface_identity.surface-identity-resolve-portable-id
                            hydrated-session
                            portable-pair
                            remap)
                          (ci.intern-composite-pair-id
                            mapped-module
                            mapped-base))
                        (=
                          (surface_identity.surface-identity-resolve-portable-id
                            hydrated-session
                            portable-triple
                            remap)
                          (ci.intern-composite-triple-id
                            mapped-module
                            mapped-base
                            mapped-alpha))
                        (=
                          (surface_identity.surface-identity-resolve-portable-id
                            hydrated-session
                            portable-template
                            remap)
                          (cis.intern-template-source-identity-raw
                            (cis.intern-structural-session-template-source-identity
                              hydrated-session
                              mapped-alpha)))
                        (=
                          (surface_identity.surface-identity-resolve-portable-id
                            hydrated-session
                            portable-fresh-local
                            remap)
                          (cis.intern-fresh-local-identity-raw
                            (cis.intern-structural-session-fresh-local-identity
                              hydrated-session
                              7
                              mapped-alpha)))
                        (=
                          portable-macro-global-reflected
                          portable-macro-global-context-alpha)
                        (=
                          portable-macro-global-declaration
                          portable-macro-global-context-alpha)
                        (=
                          (surface_identity.surface-identity-resolve-portable-id
                            hydrated-session
                            portable-macro-global
                            remap)
                          (surface-identity-test-macro-global-id
                            hydrated-session
                            mapped-module
                            mapped-alpha
                            false))
                        (=
                          (surface_identity.surface-identity-resolve-portable-id
                            hydrated-session
                            portable-macro-global-root
                            remap)
                          (surface-identity-test-macro-global-id
                            hydrated-session
                            mapped-root-module
                            mapped-base
                            true))
                        (=
                          (surface_identity.surface-identity-resolve-portable-id
                            hydrated-session
                            portable-macro-local
                            remap)
                          (surface-identity-test-macro-local-id
                            hydrated-session
                            mapped-module
                            mapped-base
                            1536
                            mapped-alpha))
                        (match (surface_identity.surface-identity-decode
                          (& copy))
                          [(Err _) false]
                          [(Ok decoded)
                            (surface_identity.surface-identity-key-eq?
                              decoded.key
                              key)])))])))])))))

(cfg
  compiler-surface-selftest
  (define (main) : i64
    (if (surface-identity-tests-ok?)
      42
      1)))

(cfg
  compiler-surface-selftest
  (define (surface-ast-decl-meta-roundtrip-ok?
    [meta : ast.AstDeclMeta]
    [comptime? : bool]
    [expected-markers : i64]) : bool
    (let
      [intern-state : ci.InternCompatState
        (ci.intern-compat-state-capture-active)]
      [structural-session : cis.InternStructuralSessionHandle
        (cis.intern-structural-session-handle-from-source-names
          (ci.intern-source-name-session-handle-from-state intern-state))]
      [context : codec.SurfaceAstWriteContext
        (codec.surface-ast-write-context-new structural-session 0 0)]
      [out : byte_buf_core.ByteBufBuilder (byte_buf_core.byte-buf-builder-new)]
      (surface_ast.surface-ast-write-decl-meta! (&mut out) (&mut context) meta)
      (let
        [bytes : (__tl_dyn-array u8)
          (byte_buf_core.byte-buf-builder-finish-array (& out))]
        [byte-count : i64 (array-length bytes)]
        [reader : codec.SurfaceAstReader
          (codec.surface-ast-reader-new
            (& bytes)
            structural-session
            (__tl_make-array i64 0))]
        [before : arena.ArenaMark (arena.mark)]
        [decoded : ast.AstDeclMeta
          (surface_ast.surface-ast-read-decl-meta! (&mut reader))]
        [after : arena.ArenaMark (arena.mark)]
        (and
          (codec.surface-ast-reader-valid? (& reader))
          (= (codec.surface-ast-reader-offset (& reader)) byte-count)
          (or comptime? (!= expected-markers 0) (arena.mark-eq? before after))
          (match (__tl-box-place decoded.value)
            [(Runtime markers)
              (and (= markers expected-markers) (not comptime?))]
            [(Comptime _ markers) (and (= markers expected-markers) comptime?)]))))))

;; `(slice 3 _ & _)` keeps its rest flag and its items through tag 7.
(cfg
  compiler-surface-selftest
  (define (surface-ast-slice-pattern-roundtrip-ok?) : bool
    (let
      [intern-state : ci.InternCompatState
        (ci.intern-compat-state-capture-active)]
      [structural-session : cis.InternStructuralSessionHandle
        (cis.intern-structural-session-handle-from-source-names
          (ci.intern-source-name-session-handle-from-state intern-state))]
      [context : codec.SurfaceAstWriteContext
        (codec.surface-ast-write-context-new structural-session 0 0)]
      [out : byte_buf_core.ByteBufBuilder (byte_buf_core.byte-buf-builder-new)]
      [items : ast.AstPatternList
        (ast.ast-pattern-cons
          (& (Literal (Int 3 "3")))
          (&
            (ast.ast-pattern-cons
              (& (Wildcard))
              (&
                (ast.ast-pattern-cons
                  (& (Wildcard))
                  (& (ast.ast-pattern-list-new)))))))]
      (expr_codec.surface-ast-write-pattern!
        (&mut out)
        (&mut context)
        (& (ast.ast-pat-slice items true))
        0)
      (let
        [bytes : (__tl_dyn-array u8)
          (byte_buf_core.byte-buf-builder-finish-array (& out))]
        [byte-count : i64 (array-length bytes)]
        [reader : codec.SurfaceAstReader
          (codec.surface-ast-reader-new
            (& bytes)
            structural-session
            (__tl_make-array i64 0))]
        [decoded : ast.AstPattern
          (expr_codec.surface-ast-read-pattern! (&mut reader))]
        (and
          (codec.surface-ast-reader-valid? (& reader))
          (= (codec.surface-ast-reader-offset (& reader)) byte-count)
          (match decoded
            [(Slice decoded-items has-rest)
              (let
                [list : ast.AstPatternList (deref decoded-items)]
                (and
                  has-rest
                  (= list.len 3)
                  (match (ast.ast-pattern-list-get
                    (& list)
                    0
                    (ast.ast-pattern-fallback))
                    [(Literal (Int 3 _)) true]
                    [_ false])))]
            [_ false]))))))

(cfg
  compiler-surface-selftest
  (define (surface-ast-decl-meta-invalid-flags-ok?) : bool
    (let
      [intern-state : ci.InternCompatState
        (ci.intern-compat-state-capture-active)]
      [structural-session : cis.InternStructuralSessionHandle
        (cis.intern-structural-session-handle-from-source-names
          (ci.intern-source-name-session-handle-from-state intern-state))]
      [out : byte_buf_core.ByteBufBuilder (byte_buf_core.byte-buf-builder-new)]
      (codec.surface-ast-write-i64! (&mut out) 0)
      (codec.surface-ast-write-i64! (&mut out) 4)
      (let
        [reader : codec.SurfaceAstReader
          (codec.surface-ast-reader-new
            (& (byte_buf_core.byte-buf-builder-finish-array (& out)))
            structural-session
            (__tl_make-array i64 0))]
        (surface_ast.surface-ast-read-decl-meta! (&mut reader))
        (not (codec.surface-ast-reader-valid? (& reader)))))))

(cfg
  compiler-surface-selftest
  (define (surface-ast-c-function-reference-decode-ok? [signature : i64]) : bool
    (let
      [intern-state : ci.InternCompatState
        (ci.intern-compat-state-capture-active)]
      [session : cis.InternStructuralSessionHandle
        (cis.intern-structural-session-handle-from-source-names
          (ci.intern-source-name-session-handle-from-state intern-state))]
      [context : codec.SurfaceAstWriteContext
        (codec.surface-ast-write-context-new session 0 0)]
      [out : byte_buf_core.ByteBufBuilder (byte_buf_core.byte-buf-builder-new)]
      (codec.surface-ast-write-i64! (&mut out) surface_ast.surface-ast-magic)
      (codec.surface-ast-write-i64!
        (&mut out)
        surface_ast.surface-ast-schema-version)
      (codec.surface-ast-write-i64! (&mut out) 0)
      (codec.surface-ast-write-i64! (&mut out) 3)
      (codec.surface-ast-write-i64! (&mut out) 0)
      (codec.surface-ast-write-type! (&mut out) (&mut context) (& (I64)))
      (codec.surface-ast-write-type! (&mut out) (&mut context) (& (Func 0 0)))
      (codec.surface-ast-write-type!
        (&mut out)
        (&mut context)
        (& (CFunc signature NonNull)))
      ;; No expression provenance; empty declaration, path, module, and seen
      ;; lists.
      (codec.surface-ast-write-i64! (&mut out) 0)
      (codec.surface-ast-write-i64! (&mut out) 0)
      (codec.surface-ast-write-i64! (&mut out) 0)
      (codec.surface-ast-write-i64! (&mut out) 0)
      (codec.surface-ast-write-i64! (&mut out) 0)
      (match (surface_ast.surface-ast-decode
        (& (byte_buf_core.byte-buf-builder-finish-array (& out)))
        session
        (& (__tl_make-array i64 0))
        (ast.ast-node-pool-context-new-with-capacities 4 1))
        [(Ok _) (= signature 1)]
        [(Limit _) false]
        [(Err message)
          (and
            (not (= signature 1))
            (surface_identity.surface-identity-string-eq?
              message
              "surface ast: C function signature must reference a function type"))]))))

(cfg
  compiler-surface-selftest
  (define (surface-ast-old-schema-rejected?) : bool
    (let
      [intern-state : ci.InternCompatState
        (ci.intern-compat-state-capture-active)]
      [structural-session : cis.InternStructuralSessionHandle
        (cis.intern-structural-session-handle-from-source-names
          (ci.intern-source-name-session-handle-from-state intern-state))]
      [out : byte_buf_core.ByteBufBuilder (byte_buf_core.byte-buf-builder-new)]
      (codec.surface-ast-write-i64! (&mut out) surface_ast.surface-ast-magic)
      (codec.surface-ast-write-i64! (&mut out) 9)
      (codec.surface-ast-write-i64! (&mut out) 0)
      (codec.surface-ast-write-i64! (&mut out) 0)
      (codec.surface-ast-write-i64! (&mut out) 0)
      (match (surface_ast.surface-ast-decode
        (& (byte_buf_core.byte-buf-builder-finish-array (& out)))
        structural-session
        (& (__tl_make-array i64 0))
        (ast.ast-node-pool-context-new-with-capacities 1 1))
        [(or (Err _) (Limit _)) true]
        [(Ok _) false]))))

(cfg
  compiler-surface-selftest
  (define (surface-ast-struct-repr-roundtrip-ok? [repr : ast.AstStructRepr]) : bool
    (let
      [intern-state : ci.InternCompatState
        (ci.intern-compat-state-capture-active)]
      [structural-session : cis.InternStructuralSessionHandle
        (cis.intern-structural-session-handle-from-source-names
          (ci.intern-source-name-session-handle-from-state intern-state))]
      [out : byte_buf_core.ByteBufBuilder (byte_buf_core.byte-buf-builder-new)]
      (surface_ast.surface-ast-write-struct-repr! (&mut out) (& repr))
      (let
        [reader : codec.SurfaceAstReader
          (codec.surface-ast-reader-new
            (& (byte_buf_core.byte-buf-builder-finish-array (& out)))
            structural-session
            (__tl_make-array i64 0))]
        [decoded : ast.AstStructRepr
          (surface_ast.surface-ast-read-struct-repr! (&mut reader))]
        (and
          (codec.surface-ast-reader-valid? (& reader))
          (= (ast.ast-struct-repr-c? decoded) (ast.ast-struct-repr-c? repr))
          (=
            (ast.ast-struct-repr-declared-align decoded)
            (ast.ast-struct-repr-declared-align repr))
          (=
            (ast.ast-struct-repr-field-declared-align decoded 0)
            (ast.ast-struct-repr-field-declared-align repr 0))
          (=
            (ast.ast-struct-repr-field-declared-align decoded 2)
            (ast.ast-struct-repr-field-declared-align repr 2)))))))

;; Every extern ABI the codec writes reads back as itself, and consumes exactly
;; its bytes. `TypeLisp` (tag 3, #8485) is written whenever a package that has
;; dependencies is itself archived: its frontend AST holds the externs its
;; loader synthesized for them.
(cfg
  compiler-surface-selftest
  (define (surface-ast-extern-abi-roundtrip-ok? [abi : ast.AstExternAbi]) : bool
    (let
      [intern-state : ci.InternCompatState
        (ci.intern-compat-state-capture-active)]
      [structural-session : cis.InternStructuralSessionHandle
        (cis.intern-structural-session-handle-from-source-names
          (ci.intern-source-name-session-handle-from-state intern-state))]
      [context : codec.SurfaceAstWriteContext
        (codec.surface-ast-write-context-new structural-session 0 0)]
      [out : byte_buf_core.ByteBufBuilder (byte_buf_core.byte-buf-builder-new)]
      (surface_ast.surface-ast-write-extern-abi!
        (&mut out)
        (&mut context)
        (& abi))
      (let
        [bytes : (__tl_dyn-array u8)
          (byte_buf_core.byte-buf-builder-finish-array (& out))]
        [byte-count : i64 (array-length bytes)]
        [reader : codec.SurfaceAstReader
          (codec.surface-ast-reader-new
            (& bytes)
            structural-session
            (__tl_make-array i64 0))]
        [decoded : ast.AstExternAbi
          (surface_ast.surface-ast-read-extern-abi! (&mut reader))]
        (and
          (codec.surface-ast-reader-valid? (& reader))
          (= (codec.surface-ast-reader-offset (& reader)) byte-count)
          (ast.ast-extern-abi-eq? (& decoded) (& abi)))))))

;; A tag past the last ABI fails the reader rather than decoding as any ABI.
(cfg
  compiler-surface-selftest
  (define (surface-ast-extern-abi-unknown-tag-rejected?) : bool
    (let
      [intern-state : ci.InternCompatState
        (ci.intern-compat-state-capture-active)]
      [structural-session : cis.InternStructuralSessionHandle
        (cis.intern-structural-session-handle-from-source-names
          (ci.intern-source-name-session-handle-from-state intern-state))]
      [out : byte_buf_core.ByteBufBuilder (byte_buf_core.byte-buf-builder-new)]
      (codec.surface-ast-write-i64! (&mut out) 4)
      (let
        [reader : codec.SurfaceAstReader
          (codec.surface-ast-reader-new
            (& (byte_buf_core.byte-buf-builder-finish-array (& out)))
            structural-session
            (__tl_make-array i64 0))]
        [_decoded : ast.AstExternAbi
          (surface_ast.surface-ast-read-extern-abi! (&mut reader))]
        (not (codec.surface-ast-reader-valid? (& reader)))))))

;; Source-like spelling of a pattern, for comparing a decoded pattern.
(cfg
  compiler-surface-selftest
  (define (surface-ast-pattern-text [pattern : ast.AstPattern]) : String
    (match pattern
      [(ast.AstPattern.Wildcard) "_"]
      [(ast.AstPattern.Binding name) (ci.intern-str name)]
      [(ast.AstPattern.Variant name items)
        (str_cat.str-cat
          "("
          (ci.intern-str name)
          (surface-ast-pattern-list-text (deref items))
          ")")]
      [(ast.AstPattern.Or items)
        (str_cat.str-cat
          "(or"
          (surface-ast-pattern-list-text (deref items))
          ")")]
      [(ast.AstPattern.Slice items has-rest)
        (let
          [list : ast.AstPatternList (deref items)]
          (if has-rest
            (str_cat.str-cat
              "(slice"
              (surface-ast-pattern-list-text-to (& list) (- list.len 1))
              " & "
              (surface-ast-pattern-text
                (ast.ast-pattern-list-get
                  (& list)
                  (- list.len 1)
                  (ast.ast-pattern-fallback)))
              ")")
            (str_cat.str-cat
              "(slice"
              (surface-ast-pattern-list-text-to (& list) list.len)
              ")")))]
      [(ast.AstPattern.Fields items)
        (str_cat.str-cat
          "(fields"
          (surface-ast-pattern-list-text (deref items))
          ")")]
      [(ast.AstPattern.Field name items)
        (let
          [sub : ast.AstPatternList (deref items)]
          (str_cat.str-cat
            "["
            (surface-ast-pattern-text (ast.ast-pattern-field-sub (& sub)))
            " "
            (ci.intern-str name)
            "]"))]
      [_ "?"])))

(cfg
  compiler-surface-selftest
  (define (surface-ast-pattern-list-text [patterns : ast.AstPatternList]) : String
    (surface-ast-pattern-list-text-to (& patterns) patterns.len)))

;; The first `end` patterns of a list, each after a space.
(cfg
  compiler-surface-selftest
  (define (surface-ast-pattern-list-text-to
    [patterns : (& patterns ast.AstPatternList)]
    [end : i64]) : String
    (let
      [text : String ""]
      (for [index (iterator.range 0 end)]
        (set!
          text
          (str_cat.str-cat
            text
            " "
            (surface-ast-pattern-text
              (ast.ast-pattern-list-get
                patterns
                index
                (ast.ast-pattern-fallback))))))
      text)))

;; Writes `pattern` and reads it back with an identity name remap over intern
;; ids below `count`. The result is the decoded pattern's text, or "invalid"
;; when either side fails or the reader does not consume exactly the bytes
;; written.
(cfg
  compiler-surface-selftest
  (define (surface-ast-pattern-roundtrip-text
    [pattern : ast.AstPattern]
    [count : i64]) : String
    (let
      [intern-state : ci.InternCompatState
        (ci.intern-compat-state-capture-active)]
      [structural-session : cis.InternStructuralSessionHandle
        (cis.intern-structural-session-handle-from-source-names
          (ci.intern-source-name-session-handle-from-state intern-state))]
      [context : codec.SurfaceAstWriteContext
        (codec.surface-ast-write-context-new structural-session count count)]
      [remap : (__tl_dyn-array i64) (__tl_make-array i64 count)]
      [out : byte_buf_core.ByteBufBuilder (byte_buf_core.byte-buf-builder-new)]
      (for [index (iterator.range 0 count)]
        (set! (array-ref remap index) index))
      (expr_codec.surface-ast-write-pattern!
        (&mut out)
        (&mut context)
        (& pattern)
        0)
      (let
        [bytes : (__tl_dyn-array u8)
          (byte_buf_core.byte-buf-builder-finish-array (& out))]
        [byte-count : i64 (array-length bytes)]
        [reader : codec.SurfaceAstReader
          (codec.surface-ast-reader-new (& bytes) structural-session remap)]
        [decoded : ast.AstPattern
          (expr_codec.surface-ast-read-pattern! (&mut reader))]
        (if (and
          (codec.surface-ast-write-valid? (& context))
          (codec.surface-ast-reader-valid? (& reader))
          (= (codec.surface-ast-reader-offset (& reader)) byte-count))
          (surface-ast-pattern-text decoded)
          "invalid")))))

;; One more than the largest of three intern ids: the remap size that covers
;; them all.
(cfg
  compiler-surface-selftest
  (define (surface-ast-intern-id-bound [a : i64] [b : i64] [c : i64]) : i64
    (+
      1
      (if (> a b)
        (if (> a c)
          a
          c)
        (if (> b c)
          b
          c)))))

;; Or-patterns and `(fields ...)` entries (AstPattern tags 8, 9 and 10) read
;; back as themselves and consume exactly their bytes.
(cfg
  compiler-surface-selftest
  (define (surface-ast-or-fields-pattern-roundtrip-ok?) : bool
    (let
      [dst-id : i64 (ci.intern "dst")]
      [field-id : i64 (ci.intern "value")]
      [variant-id : i64 (ci.intern "Load")]
      [entries : ast.AstPatternList (ast.ast-pattern-list-new)]
      [payload : ast.AstPatternList (ast.ast-pattern-list-new)]
      [alternatives : ast.AstPatternList (ast.ast-pattern-list-new)]
      (ast.ast-pattern-list-push
        (&mut entries)
        (ast.ast-pat-field field-id (ast.ast-pat-binding-id dst-id)))
      (ast.ast-pattern-list-push (&mut payload) (ast.ast-pat-binding-id dst-id))
      (ast.ast-pattern-list-push (&mut payload) ast.AstPattern.Wildcard)
      (ast.ast-pattern-list-push
        (&mut alternatives)
        (ast.ast-pat-variant-id variant-id payload))
      (ast.ast-pattern-list-push
        (&mut alternatives)
        (ast.ast-pat-fields entries))
      (surface_identity.surface-identity-string-eq?
        (surface-ast-pattern-roundtrip-text
          (ast.ast-pat-or alternatives)
          (surface-ast-intern-id-bound dst-id field-id variant-id))
        "(or (Load dst _) (fields [dst value]))"))))

;; An or-pattern over slice patterns, `(or (slice) (slice x & r))`, keeps each
;; alternative's rest flag (tag 7 inside tag 8).
(cfg
  compiler-surface-selftest
  (define (surface-ast-or-slice-pattern-roundtrip-ok?) : bool
    (let
      [x-id : i64 (ci.intern "x")]
      [rest-id : i64 (ci.intern "r")]
      [items : ast.AstPatternList (ast.ast-pattern-list-new)]
      [alternatives : ast.AstPatternList (ast.ast-pattern-list-new)]
      (ast.ast-pattern-list-push (&mut items) (ast.ast-pat-binding-id x-id))
      (ast.ast-pattern-list-push (&mut items) (ast.ast-pat-binding-id rest-id))
      (ast.ast-pattern-list-push
        (&mut alternatives)
        (ast.ast-pat-slice (ast.ast-pattern-list-new) false))
      (ast.ast-pattern-list-push
        (&mut alternatives)
        (ast.ast-pat-slice items true))
      (surface_identity.surface-identity-string-eq?
        (surface-ast-pattern-roundtrip-text
          (ast.ast-pat-or alternatives)
          (surface-ast-intern-id-bound x-id rest-id 0))
        "(or (slice) (slice x & r))"))))

;; A decoded declared alignment must be absent (0) or a power of two within
;; the parser's range, and a field list must end at a declared value; anything
;; else fails the reader instead of reaching layout.
(cfg
  compiler-surface-selftest
  (define (surface-ast-declared-align-rejected?
    [tag : i64]
    [align : i64]
    [field-count : i64]
    [field-align : i64]) : bool
    (let
      [intern-state : ci.InternCompatState
        (ci.intern-compat-state-capture-active)]
      [structural-session : cis.InternStructuralSessionHandle
        (cis.intern-structural-session-handle-from-source-names
          (ci.intern-source-name-session-handle-from-state intern-state))]
      [out : byte_buf_core.ByteBufBuilder (byte_buf_core.byte-buf-builder-new)]
      (when (>= tag 0) (codec.surface-ast-write-i64! (&mut out) tag))
      (codec.surface-ast-write-i64! (&mut out) align)
      (when
        (>= tag 0)
        (begin
          (codec.surface-ast-write-i64! (&mut out) field-count)
          (when
            (> field-count 0)
            (codec.surface-ast-write-i64! (&mut out) field-align))))
      (let
        [reader : codec.SurfaceAstReader
          (codec.surface-ast-reader-new
            (& (byte_buf_core.byte-buf-builder-finish-array (& out)))
            structural-session
            (__tl_make-array i64 0))]
        (if (>= tag 0)
          (surface_ast.surface-ast-read-struct-repr! (&mut reader))
          (begin
            (surface_ast.surface-ast-read-declared-align! (&mut reader))
            ast.AstStructRepr.Default))
        (not (codec.surface-ast-reader-valid? (& reader)))))))

(cfg
  compiler-surface-selftest
  (define (surface-ast-declared-align-tests-ok?) : bool
    (and
      (surface-ast-struct-repr-roundtrip-ok? Default)
      (surface-ast-struct-repr-roundtrip-ok? (ast.ast-struct-repr-c))
      (surface-ast-struct-repr-roundtrip-ok? (C 1 (ast.ast-no-field-aligns)))
      (surface-ast-struct-repr-roundtrip-ok? (C 4096 (ast.ast-no-field-aligns)))
      (surface-ast-struct-repr-roundtrip-ok?
        (ast.ast-struct-repr-with-field-align
          (C 32 (ast.ast-no-field-aligns))
          2
          16))
      (surface-ast-declared-align-rejected? 1 24 0 0)
      (surface-ast-declared-align-rejected? 1 8192 0 0)
      (surface-ast-declared-align-rejected? 1 -8 0 0)
      ;; A field value outside the range, and a list ending in an absent
      ;; entry, which the parser never produces.
      (surface-ast-declared-align-rejected? 1 0 1 3)
      (surface-ast-declared-align-rejected? 1 0 1 0)
      (surface-ast-declared-align-rejected? -1 3 0 0)
      (surface-ast-declared-align-rejected? -1 -1 0 0))))

(cfg
  compiler-surface-selftest
  (define (surface-ast-while-body-roundtrip-ok?) : bool
    (let
      [intern-state : ci.InternCompatState
        (ci.intern-compat-state-capture-active)]
      [session : cis.InternStructuralSessionHandle
        (cis.intern-structural-session-handle-from-source-names
          (ci.intern-source-name-session-handle-from-state intern-state))]
      [context : codec.SurfaceAstWriteContext
        (codec.surface-ast-write-context-new session 0 0)]
      [out : byte_buf_core.ByteBufBuilder (byte_buf_core.byte-buf-builder-new)]
      [body : ast.AstExprList
        (ast.ast-expr-cons
          4
          (& (ast.ast-expr-cons 5 (& (ast.ast-expr-list-new)))))]
      (expr_codec.surface-ast-write-expr!
        (&mut out)
        (&mut context)
        (& (ast.AstExpr.While 3 body)))
      (let
        [bytes : (__tl_dyn-array u8)
          (byte_buf_core.byte-buf-builder-finish-array (& out))]
        [byte-count : i64 (array-length bytes)]
        [reader : codec.SurfaceAstReader
          (codec.surface-ast-reader-new
            (& bytes)
            session
            (__tl_make-array i64 0))]
        [decoded : ast.AstExpr
          (expr_codec.surface-ast-read-expr! (&mut reader))]
        (and
          (codec.surface-ast-reader-valid? (& reader))
          (= (codec.surface-ast-reader-offset (& reader)) byte-count)
          (match decoded
            [(While condition forms)
              (and
                (= condition 3)
                (= forms.len 2)
                (= (ast.ast-expr-list-get (& forms) 0 -1) 4)
                (= (ast.ast-expr-list-get (& forms) 1 -1) 5))]
            [_ false]))))))

(cfg
  compiler-surface-selftest
  (define (surface-ast-decl-meta-tests-ok?) : bool
    (and
      (surface-ast-while-body-roundtrip-ok?)
      (surface-ast-decl-meta-roundtrip-ok?
        (ast.ast-decl-meta-runtime-shared-view)
        false
        0)
      (surface-ast-decl-meta-roundtrip-ok?
        (ast.AstDeclMeta (box (ast.AstDeclMetaValue.Runtime 1)))
        false
        1)
      (surface-ast-decl-meta-roundtrip-ok?
        (ast.AstDeclMeta (box (ast.AstDeclMetaValue.Comptime No 1)))
        true
        1)
      (surface-ast-decl-meta-roundtrip-ok?
        (ast.AstDeclMeta (box (ast.AstDeclMetaValue.Runtime 2)))
        false
        2)
      (surface-ast-decl-meta-roundtrip-ok?
        (ast.AstDeclMeta (box (ast.AstDeclMetaValue.Comptime No 3)))
        true
        3)
      (surface-ast-decl-meta-roundtrip-ok?
        (ast.ast-decl-meta-runtime-with-aggregate-markers ast.ast-decl-cold-bit)
        false
        ast.ast-decl-cold-bit)
      (surface-ast-decl-meta-invalid-flags-ok?)
      (surface-ast-extern-abi-roundtrip-ok? C)
      (surface-ast-extern-abi-roundtrip-ok? CVarargsOpen)
      (surface-ast-extern-abi-roundtrip-ok? TypeLisp)
      (surface-ast-extern-abi-unknown-tag-rejected?)
      (surface-ast-slice-pattern-roundtrip-ok?)
      (surface-ast-or-fields-pattern-roundtrip-ok?)
      (surface-ast-or-slice-pattern-roundtrip-ok?)
      (surface-ast-declared-align-tests-ok?)
      (surface-ast-old-schema-rejected?)
      (surface-ast-c-function-reference-decode-ok? 1)
      (surface-ast-c-function-reference-decode-ok? 0)
      (surface-ast-c-function-reference-decode-ok? 2)
      (surface-ast-c-function-reference-decode-ok? 3)
      (surface-ast-c-function-reference-decode-ok? 9223372036854775807))))

(cfg
  compiler-surface-selftest
  (define (surface-ast-byte-array-eq?
    [left : (__tl_dyn-array u8)]
    [right : (__tl_dyn-array u8)]) : bool
    (let
      [count : i64 (array-length left)]
      [index : i64 0]
      (if (not (= count (array-length right)))
        false
        (begin
          (while (and
            (< index count)
            (= (array-ref left index) (array-ref right index)))
            (+= index 1))
          (= index count))))))

(cfg
  compiler-surface-selftest
  (define (surface-ast-encode-deterministic
    [structural-session : cis.InternStructuralSessionHandle]
    [decls : ast.AstDeclList]
    [paths : ast.AstDeclPathList]
    [modules : (& modules ast.AstDeclModuleList)]
    [seen : sym_i64_env.SymI64Env]
    [source-pools : ast.AstNodePoolContext]
    [source-count : i64]
    [identity-count : i64]) : surface_ast.ResultSurfaceAstBytes
    (let
      [first
        (try
          (surface_ast.surface-ast-encode
            structural-session
            (& decls)
            (& paths)
            modules
            seen
            source-pools
            source-count
            identity-count))]
      [second
        (try
          (surface_ast.surface-ast-encode
            structural-session
            (& decls)
            (& paths)
            modules
            seen
            source-pools
            source-count
            identity-count))]
      (if (surface-ast-byte-array-eq?
        (owned_view.compiler-owned-shared-view first)
        second)
        (Ok first)
        (Err "surface ast: repeated encoding mismatch")))))

(cfg
  compiler-surface-selftest
  (define (surface-ast-borrowed-slice-type-ok?
    [pools : ast.AstNodePoolContext]
    [ty : ast.AstType]) : bool
    (match ty
      [(Ref region inner)
        (and
          (surface_identity.surface-identity-string-eq?
            (ci.intern-str region)
            "borrow-region")
          (match (ast.ast-node-pool-context-type-get pools inner)
            [(Slice elem)
              (match (ast.ast-node-pool-context-type-get pools elem)
                [(I64) true]
                [_ false])]
            [_ false]))]
      [_ false])))

(cfg
  compiler-surface-selftest
  (define (surface-ast-int-node-value?
    [pools : (& pools ast.AstNodePoolContext)]
    [id : i64]
    [expected : i64]) : bool
    (match (ast.ast-node-pool-context-expr-get pools id)
      [(Literal (Int value _)) (= value expected)]
      [_ false])))

(cfg
  compiler-surface-selftest
  (define (surface-ast-hydrated-tuple-set-ok? [pools : ast.AstNodePoolContext]) : bool
    (let
      [id : i64 0]
      [ok : bool false]
      ;; Compaction may change ids when declarations reach nodes in a
      ;; different order from construction. Inspect the retained shape rather
      ;; than comparing producer-generation ids.
      (while (and (not ok) (< id (ast.ast-node-pool-context-expr-len pools)))
        (match (ast.ast-node-pool-context-expr-get pools id)
          [(StructSet target field value)
            (set!
              ok
              (and
                (ast.ast-tuple-set-field-id? field)
                (= (ast.ast-tuple-set-index-from-field-id field) 3)
                (surface-ast-int-node-value? pools target 20)
                (surface-ast-int-node-value? pools value 22)))]
          [_ unit])
        (+= id 1))
      ok)))

(cfg
  compiler-surface-selftest
  (define (surface-ast-hydrated-spmd-compact-ok?
    [pools : ast.AstNodePoolContext]) : bool
    (let
      [id : i64 0]
      [ok : bool false]
      (while (and (not ok) (< id (ast.ast-node-pool-context-expr-len pools)))
        (match (ast.ast-node-pool-context-expr-get pools id)
          [(SpmdCompact compact-box)
            (match (deref compact-box)
              [(Compact index (I64) start end slot (I64) init keep body)
                (set!
                  ok
                  (and
                    (surface_identity.surface-identity-string-eq?
                      (ci.intern-str index)
                      "compact-index")
                    (surface_identity.surface-identity-string-eq?
                      (ci.intern-str slot)
                      "compact-slot")
                    (surface-ast-int-node-value? (& pools) start 20)
                    (surface-ast-int-node-value? (& pools) end 22)
                    (surface-ast-int-node-value? (& pools) init 20)
                    (match (ast.ast-node-pool-context-expr-get pools keep)
                      [(Literal (Bool true)) true]
                      [_ false])
                    (match (ast.ast-node-pool-context-expr-get pools body)
                      [(Literal (Unit)) true]
                      [_ false])))]
              [_ unit])]
          [_ unit])
        (+= id 1))
      ok)))

(cfg
  compiler-surface-selftest
  (define (surface-ast-hydrated-foreach-active-ok?
    [pools : ast.AstNodePoolContext]) : bool
    (let
      [id : i64 0]
      [ok : bool false]
      (while (and (not ok) (< id (ast.ast-node-pool-context-expr-len pools)))
        (match (ast.ast-node-pool-context-expr-get pools id)
          [(ForeachActive lane body)
            (set!
              ok
              (and
                (surface_identity.surface-identity-string-eq?
                  (ci.intern-str lane)
                  "active-lane")
                (match (ast.ast-node-pool-context-expr-get pools body)
                  [(LaneValue value)
                    (surface-ast-int-node-value? (& pools) value 20)]
                  [_ false])))]
          [_ unit])
        (+= id 1))
      ok)))

(cfg
  compiler-surface-selftest
  (define (surface-ast-push-int [pools : ast.AstNodePoolContext] [value : i64]) : i64
    (ast.ast-node-pool-context-expr-push
      pools
      (Literal (ast.ast-lit-int value)))))

;; A rank-2 domain keeps both coordinate names and all four bounds in binding
;; order through the codec.
(cfg
  compiler-surface-selftest
  (define (surface-ast-hydrated-foreach2-ok? [pools : ast.AstNodePoolContext]) : bool
    (let
      [id : i64 0]
      [ok : bool false]
      (while (and (not ok) (< id (ast.ast-node-pool-context-expr-len pools)))
        (match (ast.ast-node-pool-context-expr-get pools id)
          [(Foreach payload)
            (match (deref payload)
              [(Foreach2
                  outer
                  (I64)
                  outer-start
                  outer-end
                  inner
                  (I64)
                  inner-start
                  inner-end
                  body)
                (set!
                  ok
                  (and
                    (surface_identity.surface-identity-string-eq?
                      (ci.intern-str outer)
                      "domain-row")
                    (surface_identity.surface-identity-string-eq?
                      (ci.intern-str inner)
                      "domain-column")
                    (surface-ast-int-node-value? (& pools) outer-start 41)
                    (surface-ast-int-node-value? (& pools) outer-end 42)
                    (surface-ast-int-node-value? (& pools) inner-start 43)
                    (surface-ast-int-node-value? (& pools) inner-end 44)
                    (match (ast.ast-node-pool-context-expr-get pools body)
                      [(Literal (Unit)) true]
                      [_ false])))]
              [_ unit])]
          [_ unit])
        (+= id 1))
      ok)))

(cfg
  compiler-surface-selftest
  (define (surface-ast-invalidate-param-ok?
    [pools : ast.AstNodePoolContext]
    [params : (& params ast.AstParamList)]
    [index : i64]) : bool
    (match (ast.ast-param-list-get params index (ast.ast-param-fallback))
      [(Param name (Invalidate lifetime inner) false)
        (and
          (surface_identity.surface-identity-string-eq?
            (ci.intern-str name)
            "invalidated-owner")
          (surface_identity.surface-identity-string-eq?
            (ci.intern-str lifetime)
            "invalidated-region")
          (match (ast.ast-node-pool-context-type-get pools inner)
            [(I64) true]
            [_ false]))]
      [_ false])))

(cfg
  compiler-surface-selftest
  (define (surface-ast-c-function-param-ok?
    [pools : ast.AstNodePoolContext]
    [params : (& params ast.AstParamList)]
    [index : i64]
    [mode : ast.AstCFunctionMode]) : bool
    (match (ast.ast-param-list-get params index (ast.ast-param-fallback))
      [(Param _ (CFunc signature actual-mode) false)
        (and
          (ast.ast-c-function-mode-eq? actual-mode mode)
          (match (ast.ast-node-pool-context-type-get pools signature)
            [(Func args result)
              (let
                [items : ast.AstTypeList
                  (ast.ast-node-pool-context-type-list pools args)]
                (and
                  (= (ast.ast-type-list-len (& items)) 1)
                  (match (ast.ast-node-pool-context-type-get
                    pools
                    (ast.ast-type-list-get (& items) 0 -1))
                    [(I64) true]
                    [_ false])
                  (match (ast.ast-node-pool-context-type-get pools result)
                    [(Bool) true]
                    [_ false])))]
            [_ false]))]
      [_ false])))

(cfg
  compiler-surface-selftest
  (define (surface-ast-tests-ok?) : bool
    (let
      [_reset : unit (ci.intern-reset!)]
      [module-id : i64 (ci.intern "test.module")]
      [path-id : i64 (ci.intern "test.tl")]
      [fn-id : i64 (ci.intern "main")]
      [macro-id : i64 (ci.intern "catalog")]
      [test-id : i64 (ci.intern "metadata-test")]
      [struct-id : i64 (ci.intern "MarkedRecord")]
      [field-id : i64 (ci.intern "count")]
      [macro-param-id : i64 (ci.intern "T")]
      [macro-type-id : i64 (ci.intern "type")]
      [compact-index-id : i64 (ci.intern "compact-index")]
      [compact-slot-id : i64 (ci.intern "compact-slot")]
      [active-lane-id : i64 (ci.intern "active-lane")]
      [domain-row-id : i64 (ci.intern "domain-row")]
      [domain-column-id : i64 (ci.intern "domain-column")]
      [kind-i64-id : i64 (ci.intern "i64")]
      [kind-struct-id : i64 (ci.intern "struct")]
      [kind-type-var-id : i64 (ci.intern "type-var")]
      [source-pools : ast.AstNodePoolContext
        (ast.ast-node-pool-context-new-with-capacities 8 8)]
      [left : i64
        (ast.ast-node-pool-context-expr-push
          source-pools
          (Literal (Int 20 "20")))]
      [right : i64
        (ast.ast-node-pool-context-expr-push
          source-pools
          (Literal (Int 22 "22")))]
      [sum-inner : i64
        (ast.ast-node-pool-context-expr-push
          source-pools
          (Binary Add left right))]
      [sum : i64
        (ast.ast-expr-source-view-with-pools
          source-pools
          sum-inner
          (ast.ast-source-span 4 2 4 9))]
      [sum-form : i64
        (ast.ast-expr-source-view-with-pools
          source-pools
          sum
          (ast.ast-source-span 4 1 4 10))]
      [sum-selection : i64
        (ast.ast-expr-source-view-with-pools
          source-pools
          sum-form
          (ast.ast-source-span 3 1 5 70000))]
      [sum-outer : i64
        (ast.ast-expr-source-view-with-pools
          source-pools
          sum-selection
          (ast.ast-source-span 40 1 40 8))]
      [borrow-lifetime-id : i64 (ci.intern "borrow-region")]
      [view-param-id : i64 (ci.intern "view")]
      [nullable-param-id : i64 (ci.intern "nullable-entry")]
      [nonnull-param-id : i64 (ci.intern "nonnull-entry")]
      [unsafe-nullable-param-id : i64 (ci.intern "unsafe-nullable-entry")]
      [unsafe-nonnull-param-id : i64 (ci.intern "unsafe-nonnull-entry")]
      [invalidate-param-id : i64 (ci.intern "invalidated-owner")]
      [invalidate-lifetime-id : i64 (ci.intern "invalidated-region")]
      [c-signature : i64
        (ast.ast-node-pool-context-type-push
          source-pools
          (ast.ast-ty-func-with-pools
            source-pools
            (ast.ast-type-cons-with-pools
              source-pools
              (& (I64))
              (& (ast.ast-type-list-new)))
            (& (Bool))))]
      [slice-i64 : ast.AstType
        (ast.ast-ty-slice-with-pools source-pools (& (I64)))]
      [borrowed-slice : ast.AstType
        (ast.ast-ty-ref-with-pools
          source-pools
          borrow-lifetime-id
          (& slice-i64))]
      [body : i64
        (ast.ast-node-pool-context-expr-push
          source-pools
          (Borrow
            false
            (ast.ast-borrow-lifetime-to-id (Named borrow-lifetime-id))
            sum))]
      [tuple-set : i64
        (ast.ast-node-pool-context-expr-push
          source-pools
          (StructSet left (ast.ast-tuple-set-field-id-from-index 3) right))]
      [compact-keep : i64
        (ast.ast-node-pool-context-expr-push source-pools (Literal (Bool true)))]
      [compact-body : i64
        (ast.ast-node-pool-context-expr-push source-pools (Literal Unit))]
      [compact : i64
        (ast.ast-expr-spmd-compact-id-with-pools
          source-pools
          compact-index-id
          (I64)
          left
          right
          compact-slot-id
          (I64)
          left
          compact-keep
          compact-body)]
      [active : i64
        (ast.ast-expr-foreach-active-with-pools
          source-pools
          active-lane-id
          (ast.ast-expr-lane-value-with-pools source-pools left))]
      [domain : i64
        (ast.ast-expr-foreach2-id-with-pools
          source-pools
          domain-row-id
          (I64)
          (surface-ast-push-int source-pools 41)
          (surface-ast-push-int source-pools 42)
          domain-column-id
          (I64)
          (surface-ast-push-int source-pools 43)
          (surface-ast-push-int source-pools 44)
          (ast.ast-node-pool-context-expr-push source-pools (Literal Unit)))]
      [body-items : (__tl_dyn-array i64) (__tl_make-array i64 5)]
      [combined-body : i64
        (ast.ast-node-pool-context-expr-push
          source-pools
          (Begin
            (ast.AstExprList
              (owned_view.compiler-owned-shared-view body-items)
              5)))]
      [macro-type-kinds : ast.AstMacroTypeKindList
        (ast.ast-macro-type-kind-list-with-length 3)]
      [macro-param-slots : (__tl_dyn-array ast.AstMacroParam)
        (__tl_make-array ast.AstMacroParam 1)]
      [view-param-slots : (__tl_dyn-array ast.AstParam)
        (__tl_make-array ast.AstParam 6)]
      [decl-slots : (__tl_dyn-array ast.AstDecl)
        (__tl_make-array ast.AstDecl 4)]
      [path-slots : (__tl_dyn-array String) (__tl_make-array String 4)]
      [owner-slots : (__tl_dyn-array i64) (__tl_make-array i64 8)]
      [module-slots : (__tl_dyn-array i64) (__tl_make-array i64 4)]
      [key-modules : (__tl_dyn-array String) (__tl_make-array String 1)]
      (set! (array-ref body-items 0) body)
      (set! (array-ref body-items 1) tuple-set)
      (set! (array-ref body-items 2) compact)
      (set! (array-ref body-items 3) active)
      (set! (array-ref body-items 4) domain)
      (ast.ast-macro-type-kind-list-set! (&mut macro-type-kinds) 0 kind-i64-id)
      (ast.ast-macro-type-kind-list-set!
        (&mut macro-type-kinds)
        1
        kind-struct-id)
      (ast.ast-macro-type-kind-list-set!
        (&mut macro-type-kinds)
        2
        kind-type-var-id)
      (set!
        (array-ref macro-param-slots 0)
        (ast.AstMacroParam.Param
          macro-param-id
          (Var macro-type-id)
          false
          macro-type-kinds))
      (set!
        (array-ref view-param-slots 0)
        (ast.AstParam.Param view-param-id (deref (& borrowed-slice)) false))
      (set!
        (array-ref view-param-slots 1)
        (ast.AstParam.Param
          nullable-param-id
          (CFunc c-signature Nullable)
          false))
      (set!
        (array-ref view-param-slots 2)
        (ast.AstParam.Param nonnull-param-id (CFunc c-signature NonNull) false))
      (set!
        (array-ref view-param-slots 3)
        (ast.AstParam.Param
          unsafe-nullable-param-id
          (CFunc c-signature UnsafeNullable)
          false))
      (set!
        (array-ref view-param-slots 4)
        (ast.AstParam.Param
          unsafe-nonnull-param-id
          (CFunc c-signature UnsafeNonNull)
          false))
      (set!
        (array-ref view-param-slots 5)
        (ast.AstParam.Param
          invalidate-param-id
          (ast.ast-ty-invalidate-with-pools
            source-pools
            invalidate-lifetime-id
            (& (I64)))
          false))
      (set!
        (array-ref decl-slots 0)
        (ast.AstDecl.DefFn
          (ast.ast-decl-meta-runtime-shared-view)
          fn-id
          (ast.AstParamList view-param-slots 6)
          borrowed-slice
          combined-body
          No))
      (set!
        (array-ref decl-slots 1)
        (ast.AstDecl.DefMacro
          (ast.ast-decl-meta-runtime-shared-view)
          macro-id
          (ast.AstMacroParamList macro-param-slots 1)
          Unit
          sum-outer))
      (set!
        (array-ref decl-slots 2)
        (ast.ast-decl-test-metadata-id
          test-id
          compact-body
          (ast.ast-test-metadata-new
            (Some "surface reason")
            true
            500
            "expected assertion")
          (ast.ast-source-span 50 2 50 32)))
      (set!
        (array-ref decl-slots 3)
        (ast.ast-decl-with-aggregate-markers
          (ast.ast-decl-def-struct-id
            struct-id
            (ast.ast-struct-repr-with-field-align
              (C 16 (ast.ast-no-field-aligns))
              0
              8)
            No
            (ast.ast-field-def-cons
              (& (Def (ci.intern-syntax-id-from-raw field-id) I64 No true))
              (& (ast.ast-field-def-list-new))))
          1))
      (set! (array-ref path-slots 0) "test.tl")
      (set! (array-ref path-slots 1) "test.tl")
      (set! (array-ref path-slots 2) "test.tl")
      (set! (array-ref path-slots 3) "test.tl")
      (set! (array-ref owner-slots 0) module-id)
      (set! (array-ref owner-slots 1) module-id)
      (set! (array-ref owner-slots 2) module-id)
      (set! (array-ref owner-slots 3) module-id)
      (set! (array-ref owner-slots 4) path-id)
      (set! (array-ref owner-slots 5) path-id)
      (set! (array-ref owner-slots 6) path-id)
      (set! (array-ref owner-slots 7) path-id)
      (set! (array-ref module-slots 0) module-id)
      (set! (array-ref module-slots 1) module-id)
      (set! (array-ref module-slots 2) module-id)
      (set! (array-ref module-slots 3) module-id)
      (set! (array-ref key-modules 0) "test.tl")
      (let
        [decls : ast.AstDeclList (ast.AstDeclList decl-slots 0 4 true)]
        [paths : ast.AstDeclPathList
          (ast.AstDeclPathList path-slots owner-slots 0 4 true)]
        [modules : ast.AstDeclModuleList
          (ast.AstDeclModuleList module-slots 0 4 true)]
        [seen : sym_i64_env.SymI64Env
          (sym_i64_env.sym-i64-bind-id (sym_i64_env.sym-i64-empty) path-id 1)]
        [key : surface_identity.SurfaceIdentityKey
          (surface_identity.SurfaceIdentityKey
            "test.package"
            key-modules
            "source-hash"
            "compiler-build"
            "host")]
        [identity-payload : surface_identity.SurfaceIdentityPayload
          (surface_identity.surface-identity-capture
            (owned_view.compiler-owned-shared-view key))]
        [source-count : i64 (array-length identity-payload.source-names)]
        [identity-count : i64
          (+ source-count (array-length identity-payload.generated))]
        [intern-state : ci.InternCompatState
          (ci.intern-compat-state-capture-active)]
        [structural-session : cis.InternStructuralSessionHandle
          (cis.intern-structural-session-handle-from-source-names
            (ci.intern-source-name-session-handle-from-state intern-state))]
        (match (surface_identity.surface-identity-encode (& identity-payload))
          [(Err _) false]
          [(Ok identity-bytes)
            (match (surface-ast-encode-deterministic
              structural-session
              decls
              paths
              modules
              seen
              source-pools
              source-count
              identity-count)
              [(Err _) false]
              [(Ok ast-bytes)
                (ci.intern-reset!)
                (let
                  [_unrelated : i64 (ci.intern "unrelated")]
                  (match (surface_identity.surface-identity-hydrate
                    (& identity-bytes)
                    key)
                    [(or (Err _) (KeyMismatch _)) false]
                    [(Ok identity-hydration)
                      (let
                        [dest-pools : ast.AstNodePoolContext
                          (ast.ast-node-pool-context-new-with-capacities 8 8)]
                        [hydrated-intern-state : ci.InternCompatState
                          (ci.intern-compat-state-capture-active)]
                        [hydrated-session : cis.InternStructuralSessionHandle
                          (cis.intern-structural-session-handle-from-source-names
                            (ci.intern-source-name-session-handle-from-state
                              hydrated-intern-state))]
                        (match (surface_ast.surface-ast-decode
                          (& ast-bytes)
                          hydrated-session
                          (& identity-hydration.remap)
                          dest-pools)
                          [(or (Err _) (Limit _)) false]
                          [(Ok hydration)
                            (and
                              ;; Only the sum and its outer copy are reachable.
                              ;; Its middle positions travel with the copy.
                              (=
                                (ast.ast-node-pool-context-expr-len
                                  hydration.pools)
                                18)
                              (= (ast.ast-decl-list-len (& hydration.decls)) 4)
                              (surface_identity.surface-identity-string-eq?
                                (ci.intern-str
                                  (ast.ast-decl-path-list-owner-id
                                    (& hydration.paths)
                                    0
                                    -1))
                                "test.module")
                              (surface_identity.surface-identity-string-eq?
                                (ci.intern-str
                                  (ast.ast-decl-path-list-provenance-id
                                    (& hydration.paths)
                                    0
                                    -1))
                                "test.tl")
                              (match (owned_view.compiler-owned-array-element-shared-view
                                hydration.decls.slots
                                0)
                                [(DefFn
                                    _
                                    hydrated-name
                                    hydrated-params
                                    hydrated-ret
                                    hydrated-body
                                    _)
                                  (and
                                    (surface_identity.surface-identity-string-eq?
                                      (ci.intern-str hydrated-name)
                                      "main")
                                    (=
                                      (ast.ast-param-list-len
                                        (& hydrated-params))
                                      6)
                                    (surface-ast-invalidate-param-ok?
                                      hydration.pools
                                      (& hydrated-params)
                                      5)
                                    (surface-ast-c-function-param-ok?
                                      hydration.pools
                                      (& hydrated-params)
                                      1
                                      Nullable)
                                    (surface-ast-c-function-param-ok?
                                      hydration.pools
                                      (& hydrated-params)
                                      2
                                      NonNull)
                                    (surface-ast-c-function-param-ok?
                                      hydration.pools
                                      (& hydrated-params)
                                      3
                                      UnsafeNullable)
                                    (surface-ast-c-function-param-ok?
                                      hydration.pools
                                      (& hydrated-params)
                                      4
                                      UnsafeNonNull)
                                    (surface-ast-borrowed-slice-type-ok?
                                      hydration.pools
                                      hydrated-ret)
                                    (match (ast.ast-param-list-get
                                      (& hydrated-params)
                                      0
                                      (ast.ast-param-fallback))
                                      [(Param
                                          hydrated-param-name
                                          hydrated-param-ty
                                          false)
                                        (and
                                          (surface_identity.surface-identity-string-eq?
                                            (ci.intern-str hydrated-param-name)
                                            "view")
                                          (surface-ast-borrowed-slice-type-ok?
                                            hydration.pools
                                            hydrated-param-ty))]
                                      [_ false])
                                    (match (ast.ast-node-pool-context-expr-get
                                      hydration.pools
                                      hydrated-body)
                                      [(Begin hydrated-items)
                                        (match (ast.ast-node-pool-context-expr-get
                                          hydration.pools
                                          (ast.ast-expr-list-get
                                            hydrated-items
                                            0
                                            0))
                                          [(Borrow
                                              mutable
                                              lifetime-id
                                              hydrated-sum)
                                            (and
                                              (not mutable)
                                              (match (ast.ast-borrow-lifetime-from-id
                                                lifetime-id)
                                                [(Named name)
                                                  (surface_identity.surface-identity-string-eq?
                                                    (ci.intern-str name)
                                                    "borrow-region")]
                                                [_ false])
                                              (and
                                                (match (ast.ast-node-pool-context-expr-view-span
                                                  hydration.pools
                                                  hydrated-sum)
                                                  [(Some span)
                                                    (and
                                                      (=
                                                        (ast.ast-source-span-start-line
                                                          span)
                                                        4)
                                                      (match (ast.ast-node-pool-context-expr-located-span
                                                        hydration.pools
                                                        hydrated-sum)
                                                        [(Some located)
                                                          (ast.ast-source-span-eq?
                                                            located
                                                            span)]
                                                        [(No) false]))]
                                                  [(No) false])
                                                (match (ast.ast-node-pool-context-expr-get
                                                  hydration.pools
                                                  hydrated-sum)
                                                  [(Binary op _ _)
                                                    (match op
                                                      [(Add) true]
                                                      [_ false])]
                                                  [_ false])))]
                                          [_ false])]
                                      [_ false]))]
                                [_ false])
                              (match (& (array-ref hydration.decls.slots 1))
                                [(DefMacro
                                    _
                                    hydrated-macro-name
                                    hydrated-params
                                    _
                                    hydrated-macro-body)
                                  (and
                                    (surface_identity.surface-identity-string-eq?
                                      (ci.intern-str hydrated-macro-name)
                                      "catalog")
                                    (=
                                      (ast.ast-macro-param-list-len
                                        (& hydrated-params))
                                      1)
                                    (=
                                      (ast.ast-node-pool-context-expr-span-view-count
                                        hydration.pools
                                        hydrated-macro-body)
                                      4)
                                    (ast.ast-source-span-eq?
                                      (ast.ast-node-pool-context-expr-span-view-at
                                        hydration.pools
                                        hydrated-macro-body
                                        1)
                                      (ast.ast-source-span 4 1 4 10))
                                    (match (ast.ast-node-pool-context-expr-form-span
                                      hydration.pools
                                      hydrated-macro-body)
                                      [(Some form)
                                        (ast.ast-source-span-eq?
                                          form
                                          (ast.ast-source-span 3 1 5 70000))]
                                      [(No) false])
                                    (match (ast.ast-node-pool-context-expr-located-span
                                      hydration.pools
                                      hydrated-macro-body)
                                      [(Some located)
                                        (=
                                          (ast.ast-source-span-start-line
                                            located)
                                          4)]
                                      [_ false])
                                    (match (ast.ast-node-pool-context-expr-view-span
                                      hydration.pools
                                      hydrated-macro-body)
                                      [(Some span)
                                        (=
                                          (ast.ast-source-span-start-line span)
                                          40)]
                                      [_ false])
                                    (match (ast.ast-macro-param-list-get
                                      (& hydrated-params)
                                      0
                                      (ast.ast-macro-param-fallback))
                                      [(Param
                                          hydrated-param-name
                                          (Var hydrated-type-name)
                                          false
                                          hydrated-kinds)
                                        (and
                                          (surface_identity.surface-identity-string-eq?
                                            (ci.intern-str hydrated-param-name)
                                            "T")
                                          (surface_identity.surface-identity-string-eq?
                                            (ci.intern-str hydrated-type-name)
                                            "type")
                                          (=
                                            (ast.ast-macro-type-kind-list-len
                                              (& hydrated-kinds))
                                            3)
                                          (surface_identity.surface-identity-string-eq?
                                            (ci.intern-str
                                              (ast.ast-macro-type-kind-list-get
                                                (& hydrated-kinds)
                                                0
                                                0))
                                            "i64")
                                          (surface_identity.surface-identity-string-eq?
                                            (ci.intern-str
                                              (ast.ast-macro-type-kind-list-get
                                                (& hydrated-kinds)
                                                1
                                                0))
                                            "struct")
                                          (surface_identity.surface-identity-string-eq?
                                            (ci.intern-str
                                              (ast.ast-macro-type-kind-list-get
                                                (& hydrated-kinds)
                                                2
                                                0))
                                            "type-var"))]
                                      [_ false]))]
                                [_ false])
                              (match (& (array-ref hydration.decls.slots 2))
                                [(Test
                                    hydrated-test-name
                                    _
                                    hydrated-metadata
                                    hydrated-test-span)
                                  (and
                                    (surface_identity.surface-identity-string-eq?
                                      (ci.intern-str hydrated-test-name)
                                      "metadata-test")
                                    (=
                                      (ast.ast-source-span-start-line
                                        hydrated-test-span)
                                      50)
                                    (ast.ast-test-metadata-slow?
                                      hydrated-metadata)
                                    (=
                                      (ast.ast-test-metadata-timeout-ms
                                        hydrated-metadata)
                                      500)
                                    (surface_identity.surface-identity-string-eq?
                                      (ast.ast-test-metadata-should-fail
                                        hydrated-metadata)
                                      "expected assertion")
                                    (match (ast.ast-test-metadata-ignore-reason
                                      hydrated-metadata)
                                      [(Some reason)
                                        (surface_identity.surface-identity-string-eq?
                                          reason
                                          "surface reason")]
                                      [_ false]))]
                                [_ false])
                              (let
                                [decl (ast.ast-decl-list-ref hydration.decls 3)]
                                (and
                                  (ast.ast-decl-must-use? decl)
                                  (ast.ast-decl-has-opaque-field? decl)
                                  (ast.ast-decl-opaque-field? decl 0)))
                              (match (ast.ast-decl-list-ref hydration.decls 3)
                                [(DefStruct _ _ hydrated-repr _ _)
                                  (and
                                    (=
                                      (ast.ast-struct-repr-declared-align
                                        hydrated-repr)
                                      16)
                                    (=
                                      (ast.ast-struct-repr-field-declared-align
                                        hydrated-repr
                                        0)
                                      8))]
                                [_ false])
                              (surface-ast-hydrated-tuple-set-ok?
                                hydration.pools)
                              (surface-ast-hydrated-spmd-compact-ok?
                                hydration.pools)
                              (surface-ast-hydrated-foreach-active-ok?
                                hydration.pools)
                              (surface-ast-hydrated-foreach2-ok?
                                hydration.pools))]))]))])])))))

(cfg
  compiler-surface-selftest
  (define (surface-ast-test-metadata-row-ok? [tag : i64] [valid : bool]) : bool
    (let
      [intern-state : ci.InternCompatState
        (ci.intern-compat-state-capture-active)]
      [structural-session : cis.InternStructuralSessionHandle
        (cis.intern-structural-session-handle-from-source-names
          (ci.intern-source-name-session-handle-from-state intern-state))]
      [out : byte_buf_core.ByteBufBuilder (byte_buf_core.byte-buf-builder-new)]
      ;; Tag 1 ends immediately after the slow flag. The next row owns 42.
      (codec.surface-ast-write-i64! (&mut out) tag)
      (codec.surface-ast-write-i64! (&mut out) 0)
      (codec.surface-ast-write-i64! (&mut out) 1)
      (when
        (= tag 2)
        (codec.surface-ast-write-i64! (&mut out) -1)
        (codec.surface-ast-write-string! (&mut out) ""))
      (codec.surface-ast-write-i64! (&mut out) 42)
      (let
        [reader : codec.SurfaceAstReader
          (codec.surface-ast-reader-new
            (& (byte_buf_core.byte-buf-builder-finish-array (& out)))
            structural-session
            (__tl_make-array i64 0))]
        [metadata : ast.AstTestMetadata
          (surface_ast.surface-ast-read-test-metadata! (&mut reader))]
        (if valid
          (and
            (codec.surface-ast-reader-valid? (& reader))
            (ast.ast-test-metadata-slow? metadata)
            (= (ast.ast-test-metadata-timeout-ms metadata) 0)
            (surface_identity.surface-identity-string-eq?
              (ast.ast-test-metadata-should-fail metadata)
              "")
            (= (codec.surface-ast-read-i64! (&mut reader)) 42))
          (not (codec.surface-ast-reader-valid? (& reader))))))))

(cfg
  compiler-surface-selftest
  (define (surface-identity-resolve-boundary-ok?) : bool
    (let
      [name : i64 (ci.intern "surface-name")]
      [intern-state : ci.InternCompatState
        (ci.intern-compat-state-capture-active)]
      [structural-session : cis.InternStructuralSessionHandle
        (cis.intern-structural-session-handle-from-source-names
          (ci.intern-source-name-session-handle-from-state intern-state))]
      [remap : (__tl_dyn-array i64) (__tl_make-array i64 1)]
      (set! (array-ref remap 0) name)
      (and
        (=
          (surface_identity.surface-identity-resolve-portable-id
            structural-session
            0
            (& remap))
          name)
        (=
          (surface_identity.surface-identity-resolve-portable-id
            structural-session
            0
            (& (__tl_make-array i64 0)))
          -1)))))

(cfg
  compiler-surface-selftest
  (define (surface-identity-runtime-private-wire-tests-ok?) : bool
    (let
      [_reset0 : unit (ci.intern-reset!)]
      [uninit-mod : i64 (ci.intern "stdlib.runtime")]
      [uninit-src : i64 (ci.intern "__tl_string_eq")]
      [uninit-state : ci.InternCompatState
        (ci.intern-compat-state-capture-active)]
      [uninit-session : cis.InternStructuralSessionHandle
        (cis.intern-structural-session-handle-from-source-names
          (ci.intern-source-name-session-handle-from-state uninit-state))]
      [uninit-remap : (__tl_dyn-array i64) (__tl_make-array i64 2)]
      [_u0 : unit (set! (array-ref uninit-remap 0) uninit-mod)]
      [_u1 : unit (set! (array-ref uninit-remap 1) uninit-src)]
      [uninit-role2-id : i64
        (+
          (surface_identity.surface-identity-portable-macro-global-offset 2)
          (+ (* (+ (* 2 2) 0) 2) 1))]
      [uninit-rejected? : bool
        (=
          (surface_identity.surface-identity-resolve-portable-id
            uninit-session
            uninit-role2-id
            (& uninit-remap))
          -1)]
      [_reset : unit (ci.intern-reset!)]
      [_builtins : unit (cbi.compiler-builtin-initialize-for-parse!)]
      [alpha : i64 (ci.intern "alpha")]
      [module-id : i64 (ci.intern "module")]
      [base-id : i64 (ci.intern "base")]
      [runtime-mod-id : i64 cbi.compiler-builtin-id-runtime-module]
      [private-intrinsic-id : i64 cbi.compiler-builtin-id-tl-private-string-eq]
      [source-count : i64 (ci.intern-pool-len)]
      [identity-count : i64 source-count]
      [intern-state : ci.InternCompatState
        (ci.intern-compat-state-capture-active)]
      [session : cis.InternStructuralSessionHandle
        (cis.intern-structural-session-handle-from-source-names
          (ci.intern-source-name-session-handle-from-state intern-state))]
      [valid-runtime-private-id : i64
        (cis.intern-macro-global-identity-raw
          (cis.intern-structural-session-macro-global-identity
            session
            cis.InternMacroGlobalRole.RuntimePrivateIntrinsic
            runtime-mod-id
            private-intrinsic-id))]
      [bad-module-runtime-private-id : i64
        (cis.intern-macro-global-identity-raw
          (cis.intern-structural-session-macro-global-identity
            session
            cis.InternMacroGlobalRole.RuntimePrivateIntrinsic
            module-id
            private-intrinsic-id))]
      [bad-source-runtime-private-id : i64
        (cis.intern-macro-global-identity-raw
          (cis.intern-structural-session-macro-global-identity
            session
            cis.InternMacroGlobalRole.RuntimePrivateIntrinsic
            runtime-mod-id
            alpha))]
      [fresh-local-id : i64
        (cis.intern-fresh-local-identity-raw
          (cis.intern-structural-session-fresh-local-identity session 7 alpha))]
      [macro-local-id : i64
        (surface-identity-test-macro-local-id
          session
          module-id
          base-id
          1536
          alpha)]
      [portable-valid-runtime-private : i64
        (surface_identity.surface-identity-portable-id
          session
          valid-runtime-private-id
          source-count
          identity-count)]
      [portable-bad-module-runtime-private : i64
        (surface_identity.surface-identity-portable-id
          session
          bad-module-runtime-private-id
          source-count
          identity-count)]
      [portable-bad-source-runtime-private : i64
        (surface_identity.surface-identity-portable-id
          session
          bad-source-runtime-private-id
          source-count
          identity-count)]
      [portable-fresh-local : i64
        (surface_identity.surface-identity-portable-id
          session
          fresh-local-id
          source-count
          identity-count)]
      [portable-macro-local : i64
        (surface_identity.surface-identity-portable-id
          session
          macro-local-id
          source-count
          identity-count)]
      [expected-schema3-runtime-private : i64
        (+
          (surface_identity.surface-identity-portable-macro-global-offset
            identity-count)
          (+
            (* (+ (* 2 identity-count) runtime-mod-id) identity-count)
            private-intrinsic-id))]
      [expected-schema3-fresh-local-offset : i64
        (+
          (surface_identity.surface-identity-portable-macro-global-offset
            identity-count)
          (* 3 (* identity-count identity-count)))]
      [expected-schema3-macro-local-offset : i64
        (+
          expected-schema3-fresh-local-offset
          (*
            (surface_identity.surface-identity-fresh-local-ordinal-count)
            identity-count))]
      [remap : (__tl_dyn-array i64) (__tl_make-array i64 identity-count)]
      (for [index (iterator.range 0 identity-count)]
        (set! (array-ref remap index) index))
      (and
        uninit-rejected?
        (= surface_identity.surface-identity-schema-version 3)
        (= portable-valid-runtime-private expected-schema3-runtime-private)
        (=
          (surface_identity.surface-identity-resolve-portable-id
            session
            portable-valid-runtime-private
            (& remap))
          valid-runtime-private-id)
        (=
          (surface_identity.surface-identity-resolve-portable-id
            session
            portable-bad-module-runtime-private
            (& remap))
          -1)
        (=
          (surface_identity.surface-identity-resolve-portable-id
            session
            portable-bad-source-runtime-private
            (& remap))
          -1)
        (=
          (surface_identity.surface-identity-portable-fresh-local-offset
            identity-count)
          expected-schema3-fresh-local-offset)
        (=
          portable-fresh-local
          (+ expected-schema3-fresh-local-offset (+ (* 7 identity-count) alpha)))
        (=
          portable-macro-local
          (+
            expected-schema3-macro-local-offset
            (+
              (*
                (+
                  (* (+ (* 1536 identity-count) module-id) identity-count)
                  base-id)
                identity-count)
              alpha)))
        (=
          (surface_identity.surface-identity-resolve-portable-id
            session
            expected-schema3-fresh-local-offset
            (& remap))
          (cis.intern-fresh-local-identity-raw
            (cis.intern-structural-session-fresh-local-identity session 0 0)))
        (=
          (surface_identity.surface-identity-resolve-portable-id
            session
            portable-fresh-local
            (& remap))
          fresh-local-id)
        (=
          (surface_identity.surface-identity-resolve-portable-id
            session
            portable-macro-local
            (& remap))
          macro-local-id)))))

;; Truncated-input diagnostics of the surface readers. Each case checks the
;; whole byte_reader cursor after the read (failure flag, code, offset and
;; message, cursor offset and work), the value the reader returns, and that a
;; later read leaves the first failure in place.
(cfg
  compiler-surface-selftest
  (define (surface-reader-test-bytes [value : i64] [extra : i64]) : (__tl_dyn-array
      u8)
    (let
      [bytes : (__tl_dyn-array u8) (__tl_make-array u8 (+ 8 extra))]
      (for [index (iterator.range 0 (array-length bytes))]
        (set! (array-ref bytes index) (cast 0 : u8)))
      (if (< value 0)
        (for [index (iterator.range 0 8)]
          (set! (array-ref bytes index) (cast 255 : u8)))
        (set! (array-ref bytes 0) (cast value : u8)))
      bytes)))

(cfg
  compiler-surface-selftest
  (define (surface-reader-test-failed?
    [reader : (& reader byte_reader.ByteReader)]
    [code : i64]
    [error-offset : i64]
    [message : (& message str)]
    [offset : i64]
    [work : i64]) : bool
    (and
      (not reader.ok?)
      (= reader.error-code code)
      (= reader.error-offset error-offset)
      (surface_identity.surface-identity-string-eq?
        reader.error-message
        message)
      (= reader.offset offset)
      (= reader.work work)
      (= reader.end (array-length reader.bytes)))))

;; Read one whole u64, then one from a 3-byte tail.
(cfg
  compiler-surface-selftest
  (define (surface-identity-reader-truncation-ok?) : bool
    (let
      [message : String "surface identity: truncated u64"]
      [string-message : String "surface identity: truncated string"]
      [bytes : (__tl_dyn-array u8) (surface-reader-test-bytes 7 3)]
      [reader : byte_reader.ByteReader
        (byte_reader.new bytes byte_reader.unlimited-work)]
      [first : i64
        (surface_identity.surface-identity-reader-u64! (&mut reader))]
      [second : i64
        (surface_identity.surface-identity-reader-u64! (&mut reader))]
      [failed : bool
        (surface-reader-test-failed?
          (& reader)
          byte_reader.error-truncated
          8
          (& message)
          8
          8)]
      [sticky-u64 : i64
        (surface_identity.surface-identity-reader-u64! (&mut reader))]
      [sticky-string : String
        (surface_identity.surface-identity-reader-string! (&mut reader))]
      [long-bytes : (__tl_dyn-array u8) (surface-reader-test-bytes 4 3)]
      [long : byte_reader.ByteReader
        (byte_reader.new long-bytes byte_reader.unlimited-work)]
      [long-value : String
        (surface_identity.surface-identity-reader-string! (&mut long))]
      [negative-bytes : (__tl_dyn-array u8) (surface-reader-test-bytes -1 3)]
      [negative : byte_reader.ByteReader
        (byte_reader.new negative-bytes byte_reader.unlimited-work)]
      [negative-value : String
        (surface_identity.surface-identity-reader-string! (&mut negative))]
      (and
        (= first 7)
        (= second -1)
        failed
        (= sticky-u64 -1)
        (= (string.string-length sticky-string) 0)
        (surface-reader-test-failed?
          (& reader)
          byte_reader.error-truncated
          8
          (& message)
          8
          8)
        (= (string.string-length long-value) 0)
        (surface-reader-test-failed?
          (& long)
          byte_reader.error-truncated
          8
          (& string-message)
          8
          8)
        (= (string.string-length negative-value) 0)
        (surface-reader-test-failed?
          (& negative)
          byte_reader.error-truncated
          8
          (& string-message)
          8
          8)))))

(cfg
  compiler-surface-selftest
  (define (surface-facts-reader-truncation-ok?) : bool
    (let
      [message : String "surface facts: truncated u64"]
      [bytes : (__tl_dyn-array u8) (surface-reader-test-bytes 7 3)]
      [reader : byte_reader.ByteReader
        (byte_reader.new bytes byte_reader.unlimited-work)]
      [first : i64
        (surface_facts.surface-typecheck-fact-reader-u64! (&mut reader))]
      [second : i64
        (surface_facts.surface-typecheck-fact-reader-u64! (&mut reader))]
      [failed : bool
        (surface-reader-test-failed?
          (& reader)
          byte_reader.error-truncated
          8
          (& message)
          8
          8)]
      [sticky : i64
        (surface_facts.surface-typecheck-fact-reader-u64! (&mut reader))]
      (and
        (= first 7)
        (= second -1)
        failed
        (= sticky -1)
        (surface-reader-test-failed?
          (& reader)
          byte_reader.error-truncated
          8
          (& message)
          8
          8)))))

(cfg
  compiler-surface-selftest
  (define (surface-ast-reader-test-new [bytes : (__tl_dyn-array u8)]) : codec.SurfaceAstReader
    (let
      [intern-state : ci.InternCompatState
        (ci.intern-compat-state-capture-active)]
      [structural-session : cis.InternStructuralSessionHandle
        (cis.intern-structural-session-handle-from-source-names
          (ci.intern-source-name-session-handle-from-state intern-state))]
      (codec.surface-ast-reader-new
        (& bytes)
        structural-session
        (__tl_make-array i64 0)))))

;; A string whose declared length exceeds the remaining bytes fails in
;; `surface-ast-read-count!`, at the same cursor offset where
;; `surface-ast-read-string!` would check it again, so every truncated string
;; reports the collection-count diagnostic.
(cfg
  compiler-surface-selftest
  (define (surface-ast-reader-string-truncation-ok?
    [length : i64]
    [present : i64]) : bool
    (let
      [reader : codec.SurfaceAstReader
        (surface-ast-reader-test-new (surface-reader-test-bytes length present))]
      [value : String (codec.surface-ast-read-string! (&mut reader))]
      [expect-ok : bool (and (>= length 0) (<= length present))]
      (if expect-ok
        (and
          (codec.surface-ast-reader-valid? (& reader))
          (= (string.string-length value) length)
          (= reader.cursor.offset (+ 8 length))
          (= reader.cursor.work 8))
        (and
          (= (string.string-length value) 0)
          (surface-reader-test-failed?
            (& reader.cursor)
            byte_reader.error-invalid
            8
            "surface ast: invalid collection count"
            8
            8))))))

(cfg
  compiler-surface-selftest
  (define (surface-ast-reader-truncation-ok?) : bool
    (let
      [message : String "surface ast: truncated integer"]
      [reader : codec.SurfaceAstReader
        (surface-ast-reader-test-new (surface-reader-test-bytes 7 3))]
      [first : i64 (codec.surface-ast-read-i64! (&mut reader))]
      [second : i64 (codec.surface-ast-read-i64! (&mut reader))]
      [failed : bool
        (surface-reader-test-failed?
          (& reader.cursor)
          byte_reader.error-invalid
          8
          (& message)
          8
          8)]
      [sticky : i64 (codec.surface-ast-read-i64! (&mut reader))]
      [sticky-string : String (codec.surface-ast-read-string! (&mut reader))]
      [strings-ok : bool true]
      (for [length (iterator.range 0 6)]
        (for [present (iterator.range 0 6)]
          (unless
            (surface-ast-reader-string-truncation-ok? length present)
            (set! strings-ok false))))
      (and
        (= first 7)
        (= second 0)
        failed
        (= sticky 0)
        (= (string.string-length sticky-string) 0)
        (surface-reader-test-failed?
          (& reader.cursor)
          byte_reader.error-invalid
          8
          (& message)
          8
          8)
        strings-ok
        (surface-ast-reader-string-truncation-ok? -1 3)))))

(cfg
  compiler-surface-selftest
  (define (surface-invalid-views-rejected? [count : i64] [last-line : i64]) : bool
    (let
      [out : byte_buf_core.ByteBufBuilder (byte_buf_core.byte-buf-builder-new)]
      (codec.surface-ast-write-i64! (&mut out) count)
      (codec.surface-ast-write-span! (&mut out) (ast.ast-source-span 1 1 1 2))
      (codec.surface-ast-write-span! (&mut out) (ast.ast-source-span 2 1 2 2))
      (codec.surface-ast-write-i64! (&mut out) last-line)
      (codec.surface-ast-write-i64! (&mut out) 1)
      (codec.surface-ast-write-i64! (&mut out) 2)
      (codec.surface-ast-write-i64! (&mut out) 2)
      (let
        [reader : codec.SurfaceAstReader
          (surface-ast-reader-test-new
            (byte_buf_core.byte-buf-builder-finish-array (& out)))]
        (surface_ast.surface-ast-read-expr-provenance! (&mut reader))
        (not (codec.surface-ast-reader-valid? (& reader)))))))

(cfg
  compiler-surface-selftest
  (define (surface-reader-truncation-tests-ok?) : bool
    (and
      (surface-invalid-views-rejected? 0 3)
      (surface-invalid-views-rejected? 4 3)
      (surface-invalid-views-rejected? 9223372036854775807 3)
      (surface-invalid-views-rejected? 3 2)
      (surface-invalid-views-rejected? 3 2147483648)
      (surface-identity-reader-truncation-ok?)
      (surface-facts-reader-truncation-ok?)
      (surface-ast-reader-truncation-ok?))))

(cfg
  compiler-surface-selftest
  (define (surface-ast-selftest-main) : i64
    (if (and
      (surface-ast-decl-meta-tests-ok?)
      (surface-ast-tests-ok?)
      (surface-reader-truncation-tests-ok?)
      (surface-identity-resolve-boundary-ok?)
      (surface-identity-runtime-private-wire-tests-ok?)
      (surface-ast-test-metadata-row-ok? 1 true)
      (surface-ast-test-metadata-row-ok? 2 false)
      (surface-ast-test-metadata-row-ok? 3 false))
      42
      1)))

(cfg
  compiler-surface-selftest
  (define (surface-typecheck-facts-i64-array-eq?
    [left : (__tl_dyn-array i64)]
    [right : (__tl_dyn-array i64)]) : bool
    (let
      [index : i64 0]
      [ok : bool (= (array-length left) (array-length right))]
      (while (and ok (< index (array-length left)))
        (if (= (array-ref left index) (array-ref right index))
          (+= index 1)
          (set! ok false)))
      ok)))

(cfg
  compiler-surface-selftest
  (define (surface-typecheck-facts-eq?
    [left : surface_facts.SurfaceTypecheckFacts]
    [right : surface_facts.SurfaceTypecheckFacts]) : bool
    (and
      (= left.macro-prefix-decl-count right.macro-prefix-decl-count)
      (= left.prefix-decl-count right.prefix-decl-count)
      (= left.summary-values right.summary-values)
      (= left.summary-functions right.summary-functions)
      (= left.summary-externs right.summary-externs)
      (surface-typecheck-facts-i64-array-eq?
        left.clone-decl-keys
        right.clone-decl-keys)
      (surface-typecheck-facts-i64-array-eq?
        left.clone-root-keys
        right.clone-root-keys)
      (surface-typecheck-facts-i64-array-eq?
        left.clone-call-indices
        right.clone-call-indices))))

(cfg
  compiler-surface-selftest
  (define (surface-typecheck-facts-test-fragment-one) : surface_facts.SurfaceTypecheckFacts
    (surface_facts.SurfaceTypecheckFacts
      2
      3
      5
      7
      11
      (__tl_make-array 10 10 11)
      (__tl_make-array 20 21 22)
      (__tl_make-array 0 0 2))))

(cfg
  compiler-surface-selftest
  (define (surface-typecheck-facts-test-fragment-two) : surface_facts.SurfaceTypecheckFacts
    (surface_facts.SurfaceTypecheckFacts
      4
      5
      13
      17
      19
      (__tl_make-array 30 31)
      (__tl_make-array 40 41)
      (__tl_make-array 0 1))))

(cfg
  compiler-surface-selftest
  (define (surface-typecheck-facts-tests-ok?) : bool
    (let
      [first : surface_facts.SurfaceTypecheckFacts
        (surface-typecheck-facts-test-fragment-one)]
      [second : surface_facts.SurfaceTypecheckFacts
        (surface-typecheck-facts-test-fragment-two)]
      [bad-order : surface_facts.SurfaceTypecheckFacts
        (surface_facts.SurfaceTypecheckFacts
          1
          1
          0
          0
          0
          (__tl_make-array 50 50)
          (__tl_make-array 60 61)
          (__tl_make-array 1 0))]
      [bad-group : surface_facts.SurfaceTypecheckFacts
        (surface_facts.SurfaceTypecheckFacts
          1
          1
          0
          0
          0
          (__tl_make-array 50 51)
          (__tl_make-array 60 61)
          (__tl_make-array 0 0))]
      [builder : surface_facts.SurfaceTypecheckFactsBuilder
        (surface_facts.surface-typecheck-facts-builder-empty)]
      [ok : bool true]
      (if (or
        (not (surface_facts.surface-typecheck-facts-valid? first))
        (surface_facts.surface-typecheck-facts-valid? bad-order)
        (surface_facts.surface-typecheck-facts-valid? bad-group))
        (set! ok false)
        unit)
      (surface_facts.surface-typecheck-facts-clear!)
      (if (surface_facts.surface-typecheck-facts-publish!
        (surface_facts.surface-facts-shared-view first))
        unit
        (set! ok false))
      ;; Invalid publication is atomic: the active first fragment survives.
      (if (surface_facts.surface-typecheck-facts-publish!
        (surface_facts.surface-facts-shared-view bad-order))
        (set! ok false)
        unit)
      (if (and
        (surface_facts.surface-typecheck-facts-active?)
        (surface-typecheck-facts-eq?
          (surface_facts.surface-typecheck-facts-current)
          (surface_facts.surface-facts-shared-view first)))
        unit
        (set! ok false))
      (surface_facts.surface-typecheck-facts-clear!)
      (if (surface_facts.surface-typecheck-facts-active?)
        (set! ok false)
        unit)
      ;; A cleared publication can be reused without retaining stale facts.
      (if (surface_facts.surface-typecheck-facts-publish!
        (surface_facts.surface-facts-shared-view first))
        unit
        (set! ok false))
      (if (and
        (surface_facts.surface-typecheck-facts-active?)
        (surface-typecheck-facts-eq?
          (surface_facts.surface-typecheck-facts-current)
          (surface_facts.surface-facts-shared-view first)))
        unit
        (set! ok false))
      (surface_facts.surface-typecheck-facts-clear!)
      (match (surface_facts.surface-typecheck-facts-builder-append
        (surface_facts.surface-facts-shared-view builder)
        first)
        [(Err _) (set! ok false)]
        [(Ok next) (set! builder next)])
      ;; A rejected fragment leaves the completed prefix reusable.
      (match (surface_facts.surface-typecheck-facts-builder-append
        (surface_facts.surface-facts-shared-view builder)
        bad-order)
        [(Err _) unit]
        [(Ok _) (set! ok false)])
      (match (surface_facts.surface-typecheck-facts-builder-append
        (surface_facts.surface-facts-shared-view builder)
        second)
        [(Err _) (set! ok false)]
        [(Ok next) (set! builder next)])
      (match (surface_facts.surface-typecheck-facts-builder-finish builder)
        [(Err _) (set! ok false)]
        [(Ok composed)
          (if (and
            (= composed.macro-prefix-decl-count 6)
            (= composed.prefix-decl-count 8)
            (= composed.summary-values 18)
            (= composed.summary-functions 24)
            (= composed.summary-externs 30)
            (surface-typecheck-facts-i64-array-eq?
              (surface_facts.surface-facts-shared-view
                composed.clone-call-indices)
              (__tl_make-array 0 0 2 3 4)))
            unit
            (set! ok false))
          (if (surface_facts.surface-typecheck-facts-publish-composite!
            composed)
            unit
            (set! ok false))
          (if (and
            (surface_facts.surface-typecheck-facts-rebase-composite-macro-prefix!
              9)
            (surface_facts.surface-typecheck-facts-rebase-composite-typecheck-prefix!
              11
              20
              30
              40)
            (=
              (surface_facts.surface-typecheck-facts-current).macro-prefix-decl-count
              9)
            (=
              (surface_facts.surface-typecheck-facts-current).prefix-decl-count
              11)
            (=
              (surface_facts.surface-typecheck-facts-current).summary-values
              20)
            (surface_facts.surface-typecheck-facts-composite-active?))
            unit
            (set! ok false))])
      (surface_facts.surface-typecheck-facts-clear!)
      ok)))

(cfg
  compiler-surface-selftest
  (define (surface-typecheck-facts-selftest-main) : i64
    (if (surface-typecheck-facts-tests-ok?)
      42
      1)))

(cfg
  compiler-surface-selftest
  (defstruct CompilerSurfaceHydrateTestPayloads
    (identity-bytes (__tl_dyn-array u8))
    (ast-bytes (__tl_dyn-array u8))
    (fact-one-bytes (__tl_dyn-array u8))
    (fact-two-bytes (__tl_dyn-array u8))
    (key surface_identity.SurfaceIdentityKey)))

(cfg
  compiler-surface-selftest
  (defenum ResultCompilerSurfaceHydrateTestPayloads
    (Ok CompilerSurfaceHydrateTestPayloads)
    (Err String)))

(cfg
  compiler-surface-selftest
  (define (compiler-surface-hydrate-test-payloads) : ResultCompilerSurfaceHydrateTestPayloads
    (let
      [_reset : unit (ci.intern-reset!)]
      [decl-id : i64 (ci.intern "decl")]
      [root-id : i64 (ci.intern "root")]
      [package-modules : (__tl_dyn-array String) (__tl_make-array String 1)]
      [source-names : (__tl_dyn-array String) (__tl_make-array String 2)]
      [intern-state : ci.InternCompatState
        (ci.intern-compat-state-capture-active)]
      [structural-session : cis.InternStructuralSessionHandle
        (cis.intern-structural-session-handle-from-source-names
          (ci.intern-source-name-session-handle-from-state intern-state))]
      [key : surface_identity.SurfaceIdentityKey
        (begin
          (set! (array-ref package-modules 0) "pkg/main.tl")
          (set! (array-ref source-names 0) "decl")
          (set! (array-ref source-names 1) "root")
          (surface_identity.SurfaceIdentityKey
            "pkg"
            package-modules
            "source-hash"
            "compiler-build"
            "host"))]
      [identity-payload : surface_identity.SurfaceIdentityPayload
        (surface_identity.SurfaceIdentityPayload
          (owned_view.compiler-owned-shared-view key)
          source-names
          (__tl_make-array surface_identity.SurfaceGeneratedIdentity 0))]
      [source-pools : ast.AstNodePoolContext
        (ast.ast-node-pool-context-new-with-capacities 1 1)]
      [decls : ast.AstDeclList (ast.ast-decl-list-new)]
      [paths : ast.AstDeclPathList (ast.ast-decl-path-list-new)]
      [decl-modules : ast.AstDeclModuleList (ast.ast-decl-module-list-new)]
      [first : surface_facts.SurfaceTypecheckFacts
        (surface_facts.SurfaceTypecheckFacts
          1
          2
          3
          5
          7
          (__tl_make-array decl-id)
          (__tl_make-array root-id)
          (__tl_make-array 0))]
      [second : surface_facts.SurfaceTypecheckFacts
        (surface_facts.SurfaceTypecheckFacts
          11
          13
          17
          19
          23
          (__tl_make-array decl-id)
          (__tl_make-array root-id)
          (__tl_make-array 0))]
      [identity-bytes
        (try (surface_identity.surface-identity-encode (& identity-payload)))]
      [ast-bytes
        (try
          (surface_ast.surface-ast-encode
            structural-session
            (& decls)
            (& paths)
            decl-modules
            (sym_i64_env.sym-i64-empty)
            source-pools
            2
            2))]
      [fact-one-bytes
        (try
          (surface_facts.surface-typecheck-facts-encode
            (& first)
            structural-session
            2
            2))]
      [fact-two-bytes
        (try
          (surface_facts.surface-typecheck-facts-encode
            (& second)
            structural-session
            2
            2))]
      (Ok
        (CompilerSurfaceHydrateTestPayloads
          identity-bytes
          ast-bytes
          fact-one-bytes
          fact-two-bytes
          key)))))

(cfg
  compiler-surface-selftest
  (define (compiler-surface-hydrate-tests-ok?) : bool
    (match (compiler-surface-hydrate-test-payloads)
      [(Err _) false]
      [(Ok payloads)
        (let
          [prior : surface_facts.SurfaceTypecheckFacts
            (surface-typecheck-facts-test-fragment-one)]
          [first-hydrated : surface_facts.SurfaceTypecheckFacts
            (surface_facts.surface-typecheck-facts-empty)]
          [second-hydrated : surface_facts.SurfaceTypecheckFacts
            (surface_facts.surface-typecheck-facts-empty)]
          [pools : ast.AstNodePoolContext
            (ast.ast-node-pool-context-new-with-capacities 1 1)]
          [intern-state : ci.InternCompatState
            (ci.intern-compat-state-capture-active)]
          [structural-session : cis.InternStructuralSessionHandle
            (cis.intern-structural-session-handle-from-source-names
              (ci.intern-source-name-session-handle-from-state intern-state))]
          [ok : bool true]
          (surface_facts.surface-typecheck-facts-clear!)
          (if (surface_facts.surface-typecheck-facts-publish!
            (owned_view.compiler-owned-shared-view prior))
            unit
            (set! ok false))
          (match (surface_hydrate.compiler-surface-hydrate-payloads
            (& payloads.identity-bytes)
            (& payloads.ast-bytes)
            (& payloads.fact-one-bytes)
            payloads.key
            structural-session
            pools)
            [(Ok hydration) (set! first-hydrated hydration.facts)]
            [_ (set! ok false)])
          ;; A complete successful hydration is still pure: only the explicit
          ;; publisher may replace the previously active facts.
          (if (and
            (surface_facts.surface-typecheck-facts-active?)
            (surface-typecheck-facts-eq?
              (surface_facts.surface-typecheck-facts-current)
              prior))
            unit
            (set! ok false))
          (if (surface_facts.surface-typecheck-facts-publish!
            (owned_view.compiler-owned-shared-view first-hydrated))
            unit
            (set! ok false))
          ;; Decode a malformed second fact payload after a valid first one.
          ;; The explicitly published first hydration must remain unchanged.
          (match (surface_hydrate.compiler-surface-hydrate-payloads
            (& payloads.identity-bytes)
            (& payloads.ast-bytes)
            (& (__tl_make-array u8 0))
            payloads.key
            structural-session
            pools)
            [(Err _) unit]
            [_ (set! ok false)])
          (if (and
            (surface_facts.surface-typecheck-facts-active?)
            (surface-typecheck-facts-eq?
              (surface_facts.surface-typecheck-facts-current)
              first-hydrated))
            unit
            (set! ok false))
          (match (surface_hydrate.compiler-surface-hydrate-payloads
            (& payloads.identity-bytes)
            (& payloads.ast-bytes)
            (& payloads.fact-two-bytes)
            payloads.key
            structural-session
            pools)
            [(Ok hydration)
              (set! second-hydrated hydration.facts)
              (if (surface_facts.surface-typecheck-facts-publish!
                (owned_view.compiler-owned-shared-view second-hydrated))
                unit
                (set! ok false))]
            [_ (set! ok false)])
          ;; Rodata without an aux directory has nothing to hydrate.
          (match (tlci.tlci-aux-checked-directory (& (__tl_make-array u8 0)))
            [(Missing) unit]
            [_ (set! ok false)])
          (if (and
            (surface_facts.surface-typecheck-facts-active?)
            (surface-typecheck-facts-eq?
              (surface_facts.surface-typecheck-facts-current)
              second-hydrated))
            unit
            (set! ok false))
          (surface_facts.surface-typecheck-facts-clear!)
          ok)])))

(cfg
  compiler-surface-selftest
  (define (compiler-surface-hydrate-selftest-main) : i64
    (if (compiler-surface-hydrate-tests-ok?)
      42
      1)))