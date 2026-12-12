;; compiler_surface_ast.tl - package-agnostic serialized frontend AST surface.
(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (import stdlib.arena))
(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (import stdlib.byte_buf_core))
(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (import stdlib.byte_le))
(import stdlib.iterator)
(import stdlib.byte_reader)
(import compiler_ast_types as ast)
(import compiler_owned_view as owned_view)

;; lint-allow: unused-import -- used only by the cfg-gated surface codecs.
(import compiler_intern as ci)
(import compiler_intern_state as cis)

;; lint-allow: unused-import -- used only by the cfg-gated surface codecs.
(import compiler_surface_identity as surface_identity)
(import compiler_surface_ast_codec_core as codec)
(import compiler_surface_ast_expr as expr_codec)
(import sym_i64_env)

(defstruct SurfaceAstHydration
  (decls ast.AstDeclList)
  (paths ast.AstDeclPathList)
  (modules ast.AstDeclModuleList)
  (seen sym_i64_env.SymI64Env)
  (pools ast.AstNodePoolContext))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (defenum ResultSurfaceAstBytes
    (:must-use)
    (Ok (__tl_dyn-array u8))
    (Err String)))

(defenum ResultSurfaceAstHydration
  (:must-use)
  (Ok SurfaceAstHydration)
  (Limit String)
  (Err String))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (surface-ast-invalid-identity-message
    [session : cis.InternStructuralSessionHandle]
    [name : i64])
    (:cold) : String
    (cond
      [(ci.intern-composite-pair-id? name)
        "surface ast: composite pair contains an identity outside the package table"]
      [(ci.intern-composite-triple-id? name)
        "surface ast: composite triple contains an identity outside the package table"]
      [(match (cis.intern-structural-session-template-source-record-for-raw
          session
          name)
          [(Some _) true]
          [(No) false])
        "surface ast: template-source identity is not portable"]
      [(match (cis.intern-structural-session-fresh-local-record-for-raw
          session
          name)
          [(Some _) true]
          [(No) false])
        "surface ast: fresh-local identity is not portable"]
      [(ci.intern-generated-id-active? name)
        "surface ast: generated identity is outside the captured package table"]
      [(ci.intern-renderable-id? name)
        "surface ast: source identity is outside the captured package table"]
      [else "surface ast: encountered an unknown non-portable identity"])))

(define surface-ast-magic : i64
  3544386045472754772)
(define surface-ast-schema-version : i64
  ;; 24: AstExpr tag 0 (the removed `Spanned` source-span wrapper) is rejected.
  ;; Expression source provenance travels in a table ahead of the expression
  ;; pool instead: ascending ids, each with a positive count followed by its
  ;; own spans from innermost to outermost.
  ;;
  ;; 23: identity references use surface-identity schema 3, which adds
  ;; validated RuntimePrivateIntrinsic macro-global role code 2 (3*N^2 lane).
  ;;
  ;; 22: each struct field records its opacity after cleanup metadata.
  ;;
  ;; 21: AstExpr tag 90 adds the CloneOut scratch-form clone-out step (#8223).
  ;;
  ;; 20: AstExpr tag 46 (`init`) is retired and no longer encoded or decoded
  ;; (#7951).
  ;;
  ;; 19: AstPattern tags 8, 9 and 10 add the `(or ...)` pattern and the
  ;; `(fields ...)` pattern with its `Field` entries (a name, then a
  ;; one-item list).
  ;;
  ;; 18: aggregate marker flags admit bit 1, :opaque (#6999).
  ;;
  ;; 17: AstExpr tag 19 retains the direct while body expression list.
  ;;
  ;; 16: AstExpr tag 89 adds the rank-2 Foreach2 domain.
  ;;
  ;; 15: AstPattern tag 7 adds the `(slice ...)` pattern: a rest flag, then
  ;; the item list.
  ;;
  ;; 14: extern ABI tag 3 marks a package dependency's TypeLisp function
  ;; (#8485).
  ;;
  ;; 13: `AstStructRepr.C` carries the declared struct `(:align N)` value (0
  ;; when absent) and the per-field values up to the last declared one (#7445).
  ;;
  ;; 12: AstType tag 39 carries a lifetime-invalidating parameter (#6670).
  ;;
  ;; 11: AstExpr tags 87 and 88 add ForeachActive and LaneValue.
  ;;
  ;; 10: AstType tag 38 carries a C callable signature and nullability/effect mode.
  ;;
  ;; 9: AstDecl metadata carries aggregate marker flags.
  ;;
  ;; 8: AstDecl.Test carries boxed ignore/slow declaration metadata.
  ;;
  ;; 7: AstExpr tag 86 adds the boxed SpmdCompact payload.
  ;;
  ;; 6: identity references use surface-identity schema 2, whose template-source
  ;; and fresh-local records are capacity-independent portable components.
  ;;
  ;; 5: declaration paths encode physical provenance separately from effective
  ;; module ownership so hydrated dependency macros retain their package key.
  ;;
  ;; 4: imports no longer encode the removed legacy string-path kind.
  ;;
  ;; 3: macro type-kind constraints use a count followed by dense ordered name
  ;; ids instead of recursive Nil/Cons wire tags.
  ;;
  ;; 2: eight AstExpr variants carry AstTypeIds instead of inline AstTypes, so
  ;; their wire tags now reference the serialized type pool. `Borrow` narrowed
  ;; in memory while its wire representation remains the portable
  ;; AstBorrowLifetime encoding: named lifetimes must not serialize
  ;; producer-generation intern ids.
  ;;
  ;; The payload is source-tree keyed and fail-closed (`compiler_driver_core.tl`
  ;; requires TlciProducerIdentityAdmission.ExactMatch and degrades to re-parse),
  ;; so this is a deployment invariant rather than a format-compatibility one --
  ;; but the version still moves whenever the encoding shape does.
  24)

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (surface-ast-write-macro-type-kind-list!
    [out : (&mut out byte_buf_core.ByteBufBuilder)]
    [context : (&mut context codec.SurfaceAstWriteContext)]
    [items : (& items ast.AstMacroTypeKindList)])
    (:cold) : unit
    (let
      [count : i64 (ast.ast-macro-type-kind-list-len items)]
      (codec.surface-ast-write-i64! out count)
      (for [index (iterator.range 0 count)]
        (codec.surface-ast-write-name!
          out
          context
          (ast.ast-macro-type-kind-list-get items index 0)))
      unit)))

(define (surface-ast-read-macro-type-kind-list!
  [reader : (&mut reader codec.SurfaceAstReader)])
  (:cold) : ast.AstMacroTypeKindList
  (let
    [count : i64 (codec.surface-ast-read-count! reader)]
    [out : ast.AstMacroTypeKindList
      (ast.ast-macro-type-kind-list-with-length count)]
    (for [index (iterator.range 0 count)]
      (ast.ast-macro-type-kind-list-set!
        (&mut out)
        index
        (codec.surface-ast-read-name! reader)))
    out))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (surface-ast-write-macro-param-list!
    [out : (&mut out byte_buf_core.ByteBufBuilder)]
    [context : (&mut context codec.SurfaceAstWriteContext)]
    [params : (& ast.AstMacroParamList)])
    (:cold) : unit
    (let
      [count : i64 params.len]
      (codec.surface-ast-write-i64! out count)
      (for [index (iterator.range 0 count)]
        (match (ast.ast-array-shared-view params.slots index)
          [(Param name ty variadic type-kinds)
            (codec.surface-ast-write-name! out context name)
            (codec.surface-ast-write-type! out context (& ty))
            (codec.surface-ast-write-bool! out variadic)
            (surface-ast-write-macro-type-kind-list! out context (& type-kinds))])))))

(define (surface-ast-read-macro-param-list!
  [reader : (&mut reader codec.SurfaceAstReader)])
  (:cold) : ast.AstMacroParamList
  (let
    [count : i64 (codec.surface-ast-read-count! reader)]
    [slots : (__tl_dyn-array ast.AstMacroParam)
      (__tl_make-array ast.AstMacroParam count)]
    (for [index (iterator.range 0 count)]
      (set!
        (array-ref slots index)
        (ast.AstMacroParam.Param
          (codec.surface-ast-read-name! reader)
          (codec.surface-ast-read-type! reader)
          (codec.surface-ast-read-bool! reader)
          (surface-ast-read-macro-type-kind-list! reader))))
    (ast.AstMacroParamList slots count)))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (surface-ast-write-field-cleanup!
    [out : (&mut out byte_buf_core.ByteBufBuilder)]
    [context : (&mut context codec.SurfaceAstWriteContext)]
    [cleanup : ast.AstFieldCleanup])
    (:cold) : unit
    (match cleanup
      [(No) (codec.surface-ast-write-i64! out 0)]
      [(Fn name)
        (codec.surface-ast-write-i64! out 1)
        (codec.surface-ast-write-name!
          out
          context
          (ci.intern-syntax-id-value name))]
      [(Owned) (codec.surface-ast-write-i64! out 2)])))

(define (surface-ast-read-field-cleanup!
  [reader : (&mut reader codec.SurfaceAstReader)])
  (:cold) : ast.AstFieldCleanup
  (let
    [tag : i64 (codec.surface-ast-read-i64! reader)]
    (cond
      [(= tag 0) No]
      [(= tag 1)
        (Fn
          (ci.intern-syntax-id-from-raw (codec.surface-ast-read-name! reader)))]
      [(= tag 2) Owned]
      [else
        (codec.surface-ast-reader-fail!
          reader
          "surface ast: invalid field cleanup")
        No])))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (surface-ast-write-field-def-list!
    [out : (&mut out byte_buf_core.ByteBufBuilder)]
    [context : (&mut context codec.SurfaceAstWriteContext)]
    [fields : (& ast.AstFieldDefList)])
    (:cold) : unit
    (let
      [count : i64 fields.len]
      (codec.surface-ast-write-i64! out count)
      (for [index (iterator.range 0 count)]
        (match (ast.ast-array-shared-view fields.slots index)
          [(Def name ty cleanup opaque?)
            (codec.surface-ast-write-name!
              out
              context
              (ci.intern-syntax-id-value name))
            (codec.surface-ast-write-type! out context (& ty))
            (surface-ast-write-field-cleanup! out context cleanup)
            (codec.surface-ast-write-bool! out opaque?)])))))

(define (surface-ast-read-field-def-list!
  [reader : (&mut reader codec.SurfaceAstReader)]
  [markers : (&mut i64)])
  (:cold) : ast.AstFieldDefList
  (let
    [count : i64 (codec.surface-ast-read-count! reader)]
    [slots : (__tl_dyn-array ast.AstFieldDef)
      (__tl_make-array ast.AstFieldDef count)]
    (for [index (iterator.range 0 count)]
      (set!
        (array-ref slots index)
        (ast.AstFieldDef.Def
          (ci.intern-syntax-id-from-raw (codec.surface-ast-read-name! reader))
          (codec.surface-ast-read-type! reader)
          (surface-ast-read-field-cleanup! reader)
          (codec.surface-ast-read-bool! reader)))
      (set!
        (deref markers)
        (ast.ast-struct-markers-with-field
          (deref markers)
          (& (array-ref slots index)))))
    (ast.AstFieldDefList slots count)))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (surface-ast-write-struct-repr!
    [out : (&mut out byte_buf_core.ByteBufBuilder)]
    [repr : (& ast.AstStructRepr)])
    (:cold) : unit
    (match repr
      [(Default) (codec.surface-ast-write-i64! out 0)]
      [(C align fields)
        (codec.surface-ast-write-i64! out 1)
        (codec.surface-ast-write-i64! out align)
        (codec.surface-ast-write-i64! out (ast.ast-field-aligns-len (& fields)))
        (for [index (iterator.range 0 (ast.ast-field-aligns-len (& fields)))]
          (codec.surface-ast-write-i64!
            out
            (ast.ast-field-aligns-ref (& fields) index)))])))

;; A declared `(:align N)` value: 0 when absent, otherwise a power of two
;; within the parser's accepted range.
(define (surface-ast-read-declared-align!
  [reader : (&mut reader codec.SurfaceAstReader)])
  (:cold) : i64
  (let
    [align : i64 (codec.surface-ast-read-i64! reader)]
    (if (ast.ast-declared-align-encodable? align)
      align
      (begin
        (codec.surface-ast-reader-fail!
          reader
          "surface ast: invalid declared alignment")
        0))))

;; Field alignments name fields by index, so the list cannot outrun them.
(define (surface-ast-check-field-aligns!
  [reader : (&mut reader codec.SurfaceAstReader)]
  [repr : (& repr ast.AstStructRepr)]
  [fields : (& fields ast.AstFieldDefList)])
  (:cold) : unit
  (match repr
    [(C _ aligns)
      (when
        (> (ast.ast-field-aligns-len aligns) fields.len)
        (codec.surface-ast-reader-fail!
          reader
          "surface ast: field alignments exceed the struct's fields"))]
    [(Default) unit]))

(define (surface-ast-read-struct-repr!
  [reader : (&mut reader codec.SurfaceAstReader)])
  (:cold) : ast.AstStructRepr
  (let
    [tag : i64 (codec.surface-ast-read-i64! reader)]
    (if (= tag 0)
      Default
      (if (= tag 1)
        (let
          [align : i64 (surface-ast-read-declared-align! reader)]
          [count : i64 (codec.surface-ast-read-count! reader)]
          [fields : ast.AstFieldAligns
            (if (= count 0)
              (ast.ast-no-field-aligns)
              (ast.AstFieldAligns (__tl_make-array i64 count)))]
          (for [index (iterator.range 0 count)]
            (set!
              (array-ref fields.slots index)
              (surface-ast-read-declared-align! reader)))
          ;; The parser ends the array at the last declared field alignment.
          (when
            (and (> count 0) (= (array-ref fields.slots (- count 1)) 0))
            (codec.surface-ast-reader-fail!
              reader
              "surface ast: field alignment list ends in an absent entry"))
          (C align fields))
        (begin
          (codec.surface-ast-reader-fail!
            reader
            "surface ast: invalid struct repr")
          Default)))))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (surface-ast-write-extern-abi!
    [out : (&mut out byte_buf_core.ByteBufBuilder)]
    [context : (&mut context codec.SurfaceAstWriteContext)]
    [abi : (& ast.AstExternAbi)])
    (:cold) : unit
    (match abi
      [(C) (codec.surface-ast-write-i64! out 0)]
      [(CVarargsOpen) (codec.surface-ast-write-i64! out 1)]
      [(CVarargsTyped ty)
        (codec.surface-ast-write-i64! out 2)
        (codec.surface-ast-write-type! out context (& ty))]
      [(TypeLisp) (codec.surface-ast-write-i64! out 3)])))

(define (surface-ast-read-extern-abi!
  [reader : (&mut reader codec.SurfaceAstReader)])
  (:cold) : ast.AstExternAbi
  (let
    [tag : i64 (codec.surface-ast-read-i64! reader)]
    (cond
      [(= tag 0) C]
      [(= tag 1) CVarargsOpen]
      [(= tag 2) (CVarargsTyped (codec.surface-ast-read-type! reader))]
      [(= tag 3) TypeLisp]
      [else
        (codec.surface-ast-reader-fail!
          reader
          "surface ast: invalid extern abi")
        C])))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (surface-ast-write-extern-kind!
    [out : (&mut out byte_buf_core.ByteBufBuilder)]
    [kind : ast.AstExternKind])
    (:cold) : unit
    (codec.surface-ast-write-i64!
      out
      (match kind
        [(Value) 0]
        [(Function) 1]))))

(define (surface-ast-read-extern-kind!
  [reader : (&mut reader codec.SurfaceAstReader)])
  (:cold) : ast.AstExternKind
  (let
    [tag : i64 (codec.surface-ast-read-i64! reader)]
    (if (= tag 0)
      Value
      (if (= tag 1)
        Function
        (begin
          (codec.surface-ast-reader-fail!
            reader
            "surface ast: invalid extern kind")
          Value)))))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (surface-ast-write-extern-link-list!
    [out : (&mut out byte_buf_core.ByteBufBuilder)]
    [links : (& ast.AstExternLinkInputList)])
    (:cold) : unit
    (let
      [count : i64 links.len]
      (codec.surface-ast-write-i64! out count)
      (for [index (iterator.range 0 count)]
        (match (ast.ast-array-shared-view links.slots index)
          [(Lib text)
            (codec.surface-ast-write-i64! out 0)
            (codec.surface-ast-write-string! out text)]
          [(Search text)
            (codec.surface-ast-write-i64! out 1)
            (codec.surface-ast-write-string! out text)]
          [(Arg text)
            (codec.surface-ast-write-i64! out 2)
            (codec.surface-ast-write-string! out text)])))))

(define (surface-ast-read-extern-link-list!
  [reader : (&mut reader codec.SurfaceAstReader)])
  (:cold) : ast.AstExternLinkInputList
  (let
    [count : i64 (codec.surface-ast-read-count! reader)]
    [slots : (__tl_dyn-array ast.AstExternLinkInput)
      (__tl_make-array ast.AstExternLinkInput count)]
    (for [index (iterator.range 0 count)]
      (let
        [tag : i64 (codec.surface-ast-read-i64! reader)]
        [text : String (codec.surface-ast-read-string! reader)]
        (set!
          (array-ref slots index)
          (cond
            [(= tag 0) (ast.AstExternLinkInput.Lib text)]
            [(= tag 1) (ast.AstExternLinkInput.Search text)]
            [(= tag 2) (ast.AstExternLinkInput.Arg text)]
            [else
              (codec.surface-ast-reader-fail!
                reader
                "surface ast: invalid extern link input")
              (ast.AstExternLinkInput.Arg text)]))))
    (ast.AstExternLinkInputList slots count)))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (surface-ast-write-spmd-param-class!
    [out : (&mut out byte_buf_core.ByteBufBuilder)]
    [value : ast.AstSpmdParamClass])
    (:cold) : unit
    (codec.surface-ast-write-i64!
      out
      (match value
        [(Uniform) 0]
        [(Varying) 1]))))

(define (surface-ast-read-spmd-param-class!
  [reader : (&mut reader codec.SurfaceAstReader)])
  (:cold) : ast.AstSpmdParamClass
  (if (= (codec.surface-ast-read-i64! reader) 0)
    Uniform
    Varying))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (surface-ast-write-spmd-param-class-list!
    [out : (&mut out byte_buf_core.ByteBufBuilder)]
    [items : ast.AstSpmdParamClassList])
    (:cold) : unit
    (let
      [count : i64 items.len]
      (codec.surface-ast-write-i64! out count)
      (for [index (iterator.range 0 count)]
        (surface-ast-write-spmd-param-class! out (array-ref items.slots index))))))

(define (surface-ast-read-spmd-param-class-list!
  [reader : (&mut reader codec.SurfaceAstReader)])
  (:cold) : ast.AstSpmdParamClassList
  (let
    [count : i64 (codec.surface-ast-read-count! reader)]
    [slots : (__tl_dyn-array ast.AstSpmdParamClass)
      (__tl_make-array ast.AstSpmdParamClass count)]
    (for [index (iterator.range 0 count)]
      (set! (array-ref slots index) (surface-ast-read-spmd-param-class! reader)))
    (ast.AstSpmdParamClassList slots count)))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (surface-ast-write-spmd-result-class!
    [out : (&mut out byte_buf_core.ByteBufBuilder)]
    [value : ast.AstSpmdResultClass])
    (:cold) : unit
    (codec.surface-ast-write-i64!
      out
      (match value
        [(Unit) 0]
        [(Uniform) 1]
        [(Varying) 2]))))

(define (surface-ast-read-spmd-result-class!
  [reader : (&mut reader codec.SurfaceAstReader)])
  (:cold) : ast.AstSpmdResultClass
  (let
    [tag : i64 (codec.surface-ast-read-i64! reader)]
    (cond
      [(= tag 0) Unit]
      [(= tag 1) Uniform]
      [(= tag 2) Varying]
      [else
        (codec.surface-ast-reader-fail!
          reader
          "surface ast: invalid spmd result class")
        Unit])))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (surface-ast-write-spmd-specialization-list!
    [out : (&mut out byte_buf_core.ByteBufBuilder)]
    [items : (& ast.AstSpmdSpecializationList)])
    (:cold) : unit
    (let
      [count : i64 items.len]
      (codec.surface-ast-write-i64! out count)
      (for [index (iterator.range 0 count)]
        (let
          [item : ast.AstSpmdSpecialization
            (ast.ast-array-shared-view items.slots index)]
          (codec.surface-ast-write-i64! out item.lanes)
          (surface-ast-write-spmd-param-class-list!
            out
            (owned_view.compiler-owned-box-shared-view item.args))
          (surface-ast-write-spmd-result-class! out item.result)
          (codec.surface-ast-write-i64! out item.index-param)))
      unit)))

(define (surface-ast-read-spmd-specialization-list!
  [reader : (&mut reader codec.SurfaceAstReader)])
  (:cold) : ast.AstSpmdSpecializationList
  (let
    [count : i64 (codec.surface-ast-read-count! reader)]
    [slots : (__tl_dyn-array ast.AstSpmdSpecialization) (__tl_make-array)]
    (for [_index (iterator.range 0 count)]
      (__tl_array-push!
        slots
        (ast.AstSpmdSpecialization
          (codec.surface-ast-read-i64! reader)
          (box (surface-ast-read-spmd-param-class-list! reader))
          (surface-ast-read-spmd-result-class! reader)
          (codec.surface-ast-read-i64! reader))))
    (ast.AstSpmdSpecializationList slots count)))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  ;; Surface AST names retain their existing i64 wire representation. Convert at
  ;; the codec edge so decoded linker/interface names are checked as renderable
  ;; before entering the nominal AST fields.
  (define (surface-ast-write-fn-metadata!
    [out : (&mut out byte_buf_core.ByteBufBuilder)]
    [context : (&mut context codec.SurfaceAstWriteContext)]
    [metadata : (& ast.AstFnMetadata)])
    (:cold) : unit
    (match metadata
      [(No) (codec.surface-ast-write-i64! out 0)]
      [(Export name)
        (codec.surface-ast-write-i64! out 1)
        (codec.surface-ast-write-name! out context (ci.intern-id-value name))]
      [(SpmdCallable items)
        (codec.surface-ast-write-i64! out 2)
        (surface-ast-write-spmd-specialization-list! out (& (deref items)))])))

(define (surface-ast-read-fn-metadata!
  [reader : (&mut reader codec.SurfaceAstReader)])
  (:cold) : ast.AstFnMetadata
  (let
    [tag : i64 (codec.surface-ast-read-i64! reader)]
    (cond
      [(= tag 0) No]
      [(= tag 1)
        (Export
          (ci.intern-id-from-renderable (codec.surface-ast-read-name! reader)))]
      [(= tag 2)
        (SpmdCallable (box (surface-ast-read-spmd-specialization-list! reader)))]
      [else
        (codec.surface-ast-reader-fail!
          reader
          "surface ast: invalid function metadata")
        No])))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (surface-ast-write-imported-spmd-specialization-list!
    [out : (&mut out byte_buf_core.ByteBufBuilder)]
    [context : (&mut context codec.SurfaceAstWriteContext)]
    [items : ast.AstImportedSpmdSpecializationList])
    (:cold) : unit
    (let
      [count : i64 items.len]
      (codec.surface-ast-write-i64! out count)
      (for [index (iterator.range 0 count)]
        (let
          [item : ast.AstImportedSpmdSpecialization
            (array-ref items.slots index)]
          (codec.surface-ast-write-name!
            out
            context
            (ci.intern-id-value item.abi))
          (codec.surface-ast-write-name!
            out
            context
            (ci.intern-id-value item.backend))
          (codec.surface-ast-write-i64! out item.lanes)
          (codec.surface-ast-write-name!
            out
            context
            (ci.intern-id-value item.args))
          (codec.surface-ast-write-name!
            out
            context
            (ci.intern-id-value item.result))
          (codec.surface-ast-write-i64! out item.index-param)
          (codec.surface-ast-write-name!
            out
            context
            (ci.intern-id-value item.symbol))))
      unit)))

(define (surface-ast-read-imported-spmd-specialization-list!
  [reader : (&mut reader codec.SurfaceAstReader)])
  (:cold) : ast.AstImportedSpmdSpecializationList
  (let
    [count : i64 (codec.surface-ast-read-count! reader)]
    [slots : (__tl_dyn-array ast.AstImportedSpmdSpecialization)
      (__tl_make-array ast.AstImportedSpmdSpecialization count)]
    (for [index (iterator.range 0 count)]
      (set!
        (array-ref slots index)
        (ast.AstImportedSpmdSpecialization
          (ci.intern-id-from-renderable (codec.surface-ast-read-name! reader))
          (ci.intern-id-from-renderable (codec.surface-ast-read-name! reader))
          (codec.surface-ast-read-i64! reader)
          (ci.intern-id-from-renderable (codec.surface-ast-read-name! reader))
          (ci.intern-id-from-renderable (codec.surface-ast-read-name! reader))
          (codec.surface-ast-read-i64! reader)
          (ci.intern-id-from-renderable (codec.surface-ast-read-name! reader)))))
    (ast.AstImportedSpmdSpecializationList slots count)))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (surface-ast-write-imported-spmd-callable-list!
    [out : (&mut out byte_buf_core.ByteBufBuilder)]
    [context : (&mut context codec.SurfaceAstWriteContext)]
    [items : (& ast.AstImportedSpmdCallableList)])
    (:cold) : unit
    (let
      [count : i64 items.len]
      (codec.surface-ast-write-i64! out count)
      (for [index (iterator.range 0 count)]
        (let
          [item : ast.AstImportedSpmdCallable
            (ast.ast-array-shared-view items.slots index)]
          (codec.surface-ast-write-name!
            out
            context
            (ci.intern-id-value item.signature))
          (surface-ast-write-imported-spmd-specialization-list!
            out
            context
            item.specializations)))
      unit)))

(define (surface-ast-read-imported-spmd-callable-list!
  [reader : (&mut reader codec.SurfaceAstReader)])
  (:cold) : ast.AstImportedSpmdCallableList
  (let
    [count : i64 (codec.surface-ast-read-count! reader)]
    [slots : (__tl_dyn-array ast.AstImportedSpmdCallable)
      (__tl_make-array ast.AstImportedSpmdCallable count)]
    (for [index (iterator.range 0 count)]
      (set!
        (array-ref slots index)
        (ast.AstImportedSpmdCallable
          (ci.intern-id-from-renderable (codec.surface-ast-read-name! reader))
          (surface-ast-read-imported-spmd-specialization-list! reader))))
    (ast.AstImportedSpmdCallableList slots count)))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (surface-ast-write-imported-spmd-metadata!
    [out : (&mut out byte_buf_core.ByteBufBuilder)]
    [context : (&mut context codec.SurfaceAstWriteContext)]
    [metadata : (& ast.AstImportedSpmdMetadata)])
    (:cold) : unit
    (match metadata
      [(or (No) (Inline _ _ _)) (codec.surface-ast-write-i64! out 0)]
      [(Package _ _ name callables)
        (codec.surface-ast-write-i64! out 1)
        (codec.surface-ast-write-name! out context (ci.intern-id-value name))
        (surface-ast-write-imported-spmd-callable-list!
          out
          context
          (& (deref callables)))])))

(define (surface-ast-read-imported-spmd-metadata!
  [reader : (&mut reader codec.SurfaceAstReader)])
  (:cold) : ast.AstImportedSpmdMetadata
  (let
    [tag : i64 (codec.surface-ast-read-i64! reader)]
    (cond
      [(= tag 0) No]
      [(= tag 1)
        (let
          [name : ci.InternId
            (ci.intern-id-from-renderable (codec.surface-ast-read-name! reader))]
          [callables : ast.AstImportedSpmdCallableList
            (surface-ast-read-imported-spmd-callable-list! reader)]
          ;; Schema 8 carries the callable rows but not the validated owner
          ;; and version. Re-parse this source rather than hydrate an origin
          ;; that cannot satisfy the imported IR descriptor contract.
          (codec.surface-ast-reader-fail!
            reader
            "surface ast: imported SPMD metadata needs source validation")
          (Package "" "" name (box callables)))]
      [else
        (codec.surface-ast-reader-fail!
          reader
          "surface ast: invalid imported spmd metadata")
        No])))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (surface-ast-write-extern-metadata!
    [out : (&mut out byte_buf_core.ByteBufBuilder)]
    [context : (&mut context codec.SurfaceAstWriteContext)]
    [metadata : (& ast.AstExternMetadata)])
    (:cold) : unit
    (match metadata
      [(Metadata abi symbol links flags imported)
        (surface-ast-write-extern-abi! out context (& abi))
        (codec.surface-ast-write-name! out context (ci.intern-id-value symbol))
        (surface-ast-write-extern-link-list! out (& links))
        (codec.surface-ast-write-i64! out flags)
        (surface-ast-write-imported-spmd-metadata! out context (& imported))])))

(define (surface-ast-read-extern-metadata!
  [reader : (&mut reader codec.SurfaceAstReader)])
  (:cold) : ast.AstExternMetadata
  (Metadata
    (surface-ast-read-extern-abi! reader)
    (ci.intern-id-from-renderable (codec.surface-ast-read-name! reader))
    (surface-ast-read-extern-link-list! reader)
    (codec.surface-ast-read-i64! reader)
    (surface-ast-read-imported-spmd-metadata! reader)))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (surface-ast-write-variant-cleanup!
    [out : (&mut out byte_buf_core.ByteBufBuilder)]
    [context : (&mut context codec.SurfaceAstWriteContext)]
    [cleanup : ast.AstVariantPayloadCleanup])
    (:cold) : unit
    (match cleanup
      [(No) (codec.surface-ast-write-i64! out 0)]
      [(Fn name)
        (codec.surface-ast-write-i64! out 1)
        (codec.surface-ast-write-name!
          out
          context
          (ci.intern-syntax-id-value name))]
      [(Owned) (codec.surface-ast-write-i64! out 2)])))

(define (surface-ast-read-variant-cleanup!
  [reader : (&mut reader codec.SurfaceAstReader)])
  (:cold) : ast.AstVariantPayloadCleanup
  (let
    [tag : i64 (codec.surface-ast-read-i64! reader)]
    (cond
      [(= tag 0) No]
      [(= tag 1)
        (Fn
          (ci.intern-syntax-id-from-raw (codec.surface-ast-read-name! reader)))]
      [(= tag 2) Owned]
      [else
        (codec.surface-ast-reader-fail!
          reader
          "surface ast: invalid variant cleanup")
        No])))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (surface-ast-write-variant-def-list!
    [out : (&mut out byte_buf_core.ByteBufBuilder)]
    [context : (&mut context codec.SurfaceAstWriteContext)]
    [variants : (& ast.AstVariantDefList)])
    (:cold) : unit
    (let
      [count : i64 variants.len]
      (codec.surface-ast-write-i64! out count)
      (for [index (iterator.range 0 count)]
        (match (ast.ast-array-shared-view variants.slots index)
          [(Def name fields cleanups)
            (codec.surface-ast-write-name! out context name)
            (codec.surface-ast-write-type-list! out (& fields))
            (codec.surface-ast-write-i64! out cleanups.len)
            (for [cleanup-index (iterator.range 0 cleanups.len)]
              (surface-ast-write-variant-cleanup!
                out
                context
                (array-ref cleanups.slots cleanup-index)))])))))

(define (surface-ast-read-variant-def-list!
  [reader : (&mut reader codec.SurfaceAstReader)])
  (:cold) : ast.AstVariantDefList
  (let
    [count : i64 (codec.surface-ast-read-count! reader)]
    [slots : (__tl_dyn-array ast.AstVariantDef)
      (__tl_make-array ast.AstVariantDef count)]
    (for [index (iterator.range 0 count)]
      (let
        [name : i64 (codec.surface-ast-read-name! reader)]
        [fields : ast.AstTypeList (codec.surface-ast-read-type-list! reader)]
        [cleanup-count : i64 (codec.surface-ast-read-count! reader)]
        [cleanup-slots : (__tl_dyn-array ast.AstVariantPayloadCleanup)
          (__tl_make-array ast.AstVariantPayloadCleanup cleanup-count)]
        (for [cleanup-index (iterator.range 0 cleanup-count)]
          (set!
            (array-ref cleanup-slots cleanup-index)
            (surface-ast-read-variant-cleanup! reader)))
        (set!
          (array-ref slots index)
          (ast.AstVariantDef.Def
            name
            fields
            (ast.AstVariantPayloadCleanupList cleanup-slots cleanup-count)))))
    (ast.AstVariantDefList slots count)))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (surface-ast-write-struct-cleanup!
    [out : (&mut out byte_buf_core.ByteBufBuilder)]
    [context : (&mut context codec.SurfaceAstWriteContext)]
    [cleanup : ast.AstStructCleanup])
    (:cold) : unit
    (match cleanup
      [(No) (codec.surface-ast-write-i64! out 0)]
      [(Fn name)
        (codec.surface-ast-write-i64! out 1)
        (codec.surface-ast-write-name!
          out
          context
          (ci.intern-syntax-id-value name))])))

(define (surface-ast-read-struct-cleanup!
  [reader : (&mut reader codec.SurfaceAstReader)])
  (:cold) : ast.AstStructCleanup
  (if (= (codec.surface-ast-read-i64! reader) 0)
    No
    (Fn (ci.intern-syntax-id-from-raw (codec.surface-ast-read-name! reader)))))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (surface-ast-write-enum-cleanup!
    [out : (&mut out byte_buf_core.ByteBufBuilder)]
    [context : (&mut context codec.SurfaceAstWriteContext)]
    [cleanup : ast.AstEnumCleanup])
    (:cold) : unit
    (match cleanup
      [(No) (codec.surface-ast-write-i64! out 0)]
      [(Fn name)
        (codec.surface-ast-write-i64! out 1)
        (codec.surface-ast-write-name!
          out
          context
          (ci.intern-syntax-id-value name))])))

(define (surface-ast-read-enum-cleanup!
  [reader : (&mut reader codec.SurfaceAstReader)])
  (:cold) : ast.AstEnumCleanup
  (if (= (codec.surface-ast-read-i64! reader) 0)
    No
    (Fn (ci.intern-syntax-id-from-raw (codec.surface-ast-read-name! reader)))))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (surface-ast-write-maybe-module-name!
    [out : (&mut out byte_buf_core.ByteBufBuilder)]
    [context : (&mut context codec.SurfaceAstWriteContext)]
    [value : ast.AstMaybeModuleName])
    (:cold) : unit
    (match value
      [(No) (codec.surface-ast-write-i64! out 0)]
      [(Some name)
        (codec.surface-ast-write-i64! out 1)
        (codec.surface-ast-write-name! out context name)])))

(define (surface-ast-read-maybe-module-name!
  [reader : (&mut reader codec.SurfaceAstReader)])
  (:cold) : ast.AstMaybeModuleName
  (if (= (codec.surface-ast-read-i64! reader) 0)
    No
    (Some (codec.surface-ast-read-name! reader))))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (surface-ast-write-maybe-import-alias!
    [out : (&mut out byte_buf_core.ByteBufBuilder)]
    [context : (&mut context codec.SurfaceAstWriteContext)]
    [value : ast.AstMaybeImportAlias])
    (:cold) : unit
    (match value
      [(No) (codec.surface-ast-write-i64! out 0)]
      [(Some name)
        (codec.surface-ast-write-i64! out 1)
        (codec.surface-ast-write-name! out context name)])))

(define (surface-ast-read-maybe-import-alias!
  [reader : (&mut reader codec.SurfaceAstReader)])
  (:cold) : ast.AstMaybeImportAlias
  (if (= (codec.surface-ast-read-i64! reader) 0)
    No
    (Some (codec.surface-ast-read-name! reader))))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (surface-ast-write-import-kind!
    [out : (&mut out byte_buf_core.ByteBufBuilder)]
    [context : (&mut context codec.SurfaceAstWriteContext)]
    [kind : ast.AstImportKind])
    (:cold) : unit
    (match kind
      [(Module) (codec.surface-ast-write-i64! out 0)]
      [(ModuleAll) (codec.surface-ast-write-i64! out 3)]
      [(ModuleItem item)
        (codec.surface-ast-write-i64! out 4)
        (codec.surface-ast-write-name! out context item)]
      [(Macro call module-name)
        (codec.surface-ast-write-i64! out 1)
        (codec.surface-ast-write-i64! out call)
        (surface-ast-write-maybe-module-name! out context module-name)]
      [(MacroDecls call module-name)
        (codec.surface-ast-write-i64! out 2)
        (codec.surface-ast-write-i64! out call)
        (surface-ast-write-maybe-module-name! out context module-name)])))

(define (surface-ast-read-import-kind!
  [reader : (&mut reader codec.SurfaceAstReader)])
  (:cold) : ast.AstImportKind
  (let
    [tag : i64 (codec.surface-ast-read-i64! reader)]
    (cond
      [(= tag 0) Module]
      [(= tag 1)
        (Macro
          (codec.surface-ast-read-i64! reader)
          (surface-ast-read-maybe-module-name! reader))]
      [(= tag 2)
        (MacroDecls
          (codec.surface-ast-read-i64! reader)
          (surface-ast-read-maybe-module-name! reader))]
      [(= tag 3) ModuleAll]
      [(= tag 4) (ModuleItem (codec.surface-ast-read-name! reader))]
      [else
        (codec.surface-ast-reader-fail!
          reader
          "surface ast: invalid import kind")
        Module])))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (surface-ast-write-import-spec!
    [out : (&mut out byte_buf_core.ByteBufBuilder)]
    [context : (&mut context codec.SurfaceAstWriteContext)]
    [spec : (& ast.AstImportSpec)])
    (:cold) : unit
    (match (owned_view.compiler-owned-reference-shared-view spec)
      [(Spec kind path module-name alias span)
        (surface-ast-write-import-kind! out context kind)
        (codec.surface-ast-write-string! out path)
        (surface-ast-write-maybe-module-name! out context module-name)
        (surface-ast-write-maybe-import-alias! out context alias)
        (codec.surface-ast-write-span! out (deref span))])))

(define (surface-ast-read-import-spec!
  [reader : (&mut reader codec.SurfaceAstReader)])
  (:cold) : ast.AstImportSpec
  (Spec
    (surface-ast-read-import-kind! reader)
    (codec.surface-ast-read-string! reader)
    (surface-ast-read-maybe-module-name! reader)
    (surface-ast-read-maybe-import-alias! reader)
    (box (codec.surface-ast-read-span! reader))))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (surface-ast-write-dispatch-variant-list!
    [out : (&mut out byte_buf_core.ByteBufBuilder)]
    [context : (&mut context codec.SurfaceAstWriteContext)]
    [variants : (& ast.AstDispatchVariantList)])
    (:cold) : unit
    (let
      [count : i64 variants.len]
      (codec.surface-ast-write-i64! out count)
      (for [index (iterator.range 0 count)]
        (match (array-ref variants.slots index)
          [(Variant isa name)
            (codec.surface-ast-write-i64!
              out
              (match isa
                [(Scalar) 0]
                [(Avx2) 1]
                [(Avx512) 2]))
            (codec.surface-ast-write-name! out context name)])))))

(define (surface-ast-read-dispatch-variant-list!
  [reader : (&mut reader codec.SurfaceAstReader)])
  (:cold) : ast.AstDispatchVariantList
  (let
    [count : i64 (codec.surface-ast-read-count! reader)]
    [slots : (__tl_dyn-array ast.AstDispatchVariant)
      (__tl_make-array ast.AstDispatchVariant count)]
    (for [index (iterator.range 0 count)]
      (let
        [tag : i64 (codec.surface-ast-read-i64! reader)]
        [isa : ast.AstDispatchIsa
          (cond
            [(= tag 0) Scalar]
            [(= tag 1) Avx2]
            [(= tag 2) Avx512]
            [else
              (codec.surface-ast-reader-fail!
                reader
                "surface ast: invalid dispatch isa")
              Scalar])]
        (set!
          (array-ref slots index)
          (ast.AstDispatchVariant.Variant
            isa
            (codec.surface-ast-read-name! reader)))))
    (ast.AstDispatchVariantList slots count)))

;; The surface keeps public aggregate and function markers. Opaque-field bits
;; are local to their declarations.
(define surface-ast-decl-marker-mask : i64
  (bit-or 3 ast.ast-decl-cold-bit))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (surface-ast-write-decl-meta!
    [out : (&mut out byte_buf_core.ByteBufBuilder)]
    [_context : (&mut context codec.SurfaceAstWriteContext)]
    [meta : ast.AstDeclMeta])
    (:cold) : unit
    (match (deref meta.value)
      [(Runtime markers)
        (codec.surface-ast-write-i64! out 0)
        (codec.surface-ast-write-i64!
          out
          (bit-and markers surface-ast-decl-marker-mask))]
      [(Comptime generated markers)
        (codec.surface-ast-write-i64! out 1)
        (codec.surface-ast-write-i64!
          out
          (bit-and markers surface-ast-decl-marker-mask))
        (match generated
          [(No) (codec.surface-ast-write-i64! out 0)]
          [(Some generator item args key)
            (codec.surface-ast-write-i64! out 1)
            (codec.surface-ast-write-string! out generator)
            (codec.surface-ast-write-string! out item)
            (expr_codec.surface-ast-write-expr-list! out (& args))
            (codec.surface-ast-write-string! out key)])])))

(define (surface-ast-read-decl-meta!
  [reader : (&mut reader codec.SurfaceAstReader)])
  (:cold) : ast.AstDeclMeta
  (let
    [tag : i64 (codec.surface-ast-read-i64! reader)]
    (if (or (= tag 0) (= tag 1))
      (let
        [markers : i64 (codec.surface-ast-read-i64! reader)]
        (if (= (bit-and markers surface-ast-decl-marker-mask) markers)
          (if (= tag 0)
            (ast.ast-decl-meta-runtime-with-aggregate-markers markers)
            (surface-ast-read-comptime-decl-meta! reader markers))
          (begin
            (codec.surface-ast-reader-fail!
              reader
              "surface ast: invalid declaration marker flags")
            (ast.ast-decl-meta-runtime-shared-view))))
      (begin
        (codec.surface-ast-reader-fail!
          reader
          "surface ast: invalid declaration metadata")
        (ast.ast-decl-meta-runtime-shared-view)))))

(define (surface-ast-read-comptime-decl-meta!
  [reader : (&mut reader codec.SurfaceAstReader)]
  [markers : i64])
  (:cold) : ast.AstDeclMeta
  (let
    [generated-tag : i64 (codec.surface-ast-read-i64! reader)]
    [generated : ast.AstGeneratedDeclMeta
      (if (= generated-tag 0)
        No
        (if (= generated-tag 1)
          (Some
            (codec.surface-ast-read-string! reader)
            (codec.surface-ast-read-string! reader)
            (expr_codec.surface-ast-read-expr-list! reader)
            (codec.surface-ast-read-string! reader))
          (begin
            (codec.surface-ast-reader-fail!
              reader
              "surface ast: invalid generated declaration metadata")
            No)))]
    (ast.AstDeclMeta (box (ast.AstDeclMetaValue.Comptime generated markers)))))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (surface-ast-write-test-metadata!
    [out : (&mut out byte_buf_core.ByteBufBuilder)]
    [metadata : ast.AstTestMetadata])
    (:cold) : unit
    (match (deref metadata.value)
      [(None) (codec.surface-ast-write-i64! out 0)]
      [(Metadata ignore-reason slow timeout-ms should-fail)
        (let
          [extended : bool
            (or
              (> timeout-ms 0)
              (not
                (surface_identity.surface-identity-string-eq? should-fail "")))]
          (codec.surface-ast-write-i64!
            out
            (if extended
              2
              1))
          (match ignore-reason
            [(No) (codec.surface-ast-write-i64! out 0)]
            [(Some reason)
              (codec.surface-ast-write-i64! out 1)
              (codec.surface-ast-write-string! out reason)])
          (codec.surface-ast-write-i64!
            out
            (if slow
              1
              0))
          (when
            extended
            (codec.surface-ast-write-i64! out timeout-ms)
            (codec.surface-ast-write-string! out should-fail)))])))

(define (surface-ast-read-test-metadata!
  [reader : (&mut reader codec.SurfaceAstReader)])
  (:cold) : ast.AstTestMetadata
  (let
    [tag : i64 (codec.surface-ast-read-i64! reader)]
    (cond
      [(= tag 0) (ast.ast-test-metadata-none-shared-view)]
      [(or (= tag 1) (= tag 2))
        (let
          [ignore-tag : i64 (codec.surface-ast-read-i64! reader)]
          [ignore-reason : ast.AstTestIgnoreReason
            (cond
              [(= ignore-tag 0) No]
              [(= ignore-tag 1)
                (let
                  [reason : String (codec.surface-ast-read-string! reader)]
                  (if (surface_identity.surface-identity-string-eq? reason "")
                    (codec.surface-ast-reader-fail!
                      reader
                      "surface ast: empty test ignore reason")
                    unit)
                  (Some reason))]
              [else
                (codec.surface-ast-reader-fail!
                  reader
                  "surface ast: invalid test ignore metadata")
                No])]
          [slow-tag : i64 (codec.surface-ast-read-i64! reader)]
          [slow : bool
            (cond
              [(= slow-tag 0) false]
              [(= slow-tag 1) true]
              [else
                (codec.surface-ast-reader-fail!
                  reader
                  "surface ast: invalid test slow metadata")
                false])]
          [timeout-ms : i64
            (if (= tag 2)
              (codec.surface-ast-read-i64! reader)
              0)]
          [should-fail : String
            (if (= tag 2)
              (codec.surface-ast-read-string! reader)
              "")]
          (when
            (or
              (< timeout-ms 0)
              (and
                (= tag 2)
                (= timeout-ms 0)
                (surface_identity.surface-identity-string-eq? should-fail "")))
            (codec.surface-ast-reader-fail!
              reader
              "surface ast: invalid extended test metadata"))
          (ast.ast-test-metadata-new ignore-reason slow timeout-ms should-fail))]
      [else
        (codec.surface-ast-reader-fail!
          reader
          "surface ast: invalid test metadata")
        (ast.ast-test-metadata-none-shared-view)])))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (surface-ast-write-decl!
    [out : (&mut out byte_buf_core.ByteBufBuilder)]
    [context : (&mut context codec.SurfaceAstWriteContext)]
    [decl : (& ast.AstDecl)]
    [depth : i64])
    (:cold) : unit
    (unless (codec.surface-ast-writer-check-depth! context depth) (return unit))
    (match (owned_view.compiler-owned-reference-shared-view decl)
      [(Module name)
        (codec.surface-ast-write-i64! out 0)
        (codec.surface-ast-write-name! out context name)]
      [(ModuleBody name body)
        (codec.surface-ast-write-i64! out 1)
        (codec.surface-ast-write-name! out context name)
        (surface-ast-write-decl-list! out context (& (deref body)) (+ depth 1))]
      [(Def meta name maybe-ty value)
        (codec.surface-ast-write-i64! out 2)
        (surface-ast-write-decl-meta! out context meta)
        (codec.surface-ast-write-name! out context name)
        (codec.surface-ast-write-maybe-type! out context (& maybe-ty))
        (codec.surface-ast-write-i64! out value)]
      [(DefFn meta name params ret body metadata)
        (codec.surface-ast-write-i64! out 3)
        (surface-ast-write-decl-meta! out context meta)
        (codec.surface-ast-write-name! out context name)
        (expr_codec.surface-ast-write-param-list! out context (& params))
        (codec.surface-ast-write-type! out context (& ret))
        (codec.surface-ast-write-i64! out body)
        (surface-ast-write-fn-metadata! out context (& metadata))]
      [(DefMacro meta name params ret body)
        (codec.surface-ast-write-i64! out 4)
        (surface-ast-write-decl-meta! out context meta)
        (codec.surface-ast-write-name! out context name)
        (surface-ast-write-macro-param-list! out context (& params))
        (codec.surface-ast-write-type! out context (& ret))
        (codec.surface-ast-write-i64! out body)]
      [(Extern meta name kind metadata ty)
        (codec.surface-ast-write-i64! out 5)
        (surface-ast-write-decl-meta! out context meta)
        (codec.surface-ast-write-name! out context name)
        (surface-ast-write-extern-kind! out kind)
        (surface-ast-write-extern-metadata! out context (& (deref metadata)))
        (codec.surface-ast-write-type! out context (& ty))]
      [(DefEnum meta name cleanup variants)
        (codec.surface-ast-write-i64! out 6)
        (surface-ast-write-decl-meta! out context meta)
        (codec.surface-ast-write-name! out context name)
        (surface-ast-write-enum-cleanup! out context cleanup)
        (surface-ast-write-variant-def-list! out context (& variants))]
      [(DefEnumLifetimes meta name lifetimes cleanup variants)
        (codec.surface-ast-write-i64! out 7)
        (surface-ast-write-decl-meta! out context meta)
        (codec.surface-ast-write-name! out context name)
        (codec.surface-ast-write-lifetime-list! out context (& lifetimes))
        (surface-ast-write-enum-cleanup! out context cleanup)
        (surface-ast-write-variant-def-list! out context (& variants))]
      [(DefStruct meta name repr cleanup fields)
        (codec.surface-ast-write-i64! out 8)
        (surface-ast-write-decl-meta! out context meta)
        (codec.surface-ast-write-name! out context name)
        (surface-ast-write-struct-repr! out (& repr))
        (surface-ast-write-struct-cleanup! out context cleanup)
        (surface-ast-write-field-def-list! out context (& fields))]
      [(DefStructLifetimes meta name lifetimes repr cleanup fields)
        (codec.surface-ast-write-i64! out 9)
        (surface-ast-write-decl-meta! out context meta)
        (codec.surface-ast-write-name! out context name)
        (codec.surface-ast-write-lifetime-list! out context (& lifetimes))
        (surface-ast-write-struct-repr! out (& repr))
        (surface-ast-write-struct-cleanup! out context cleanup)
        (surface-ast-write-field-def-list! out context (& fields))]
      [(Import meta spec)
        (codec.surface-ast-write-i64! out 10)
        (surface-ast-write-decl-meta! out context meta)
        (surface-ast-write-import-spec! out context (& spec))]
      [(IncludeStr name path)
        (codec.surface-ast-write-i64! out 11)
        (codec.surface-ast-write-name! out context name)
        (codec.surface-ast-write-string! out path)]
      [(IncludeStrComptime name path)
        (codec.surface-ast-write-i64! out 12)
        (codec.surface-ast-write-name! out context name)
        (codec.surface-ast-write-string! out path)]
      [(IncludeStrLzss name path)
        (codec.surface-ast-write-i64! out 13)
        (codec.surface-ast-write-name! out context name)
        (codec.surface-ast-write-string! out path)]
      [(IncludeBin name path)
        (codec.surface-ast-write-i64! out 14)
        (codec.surface-ast-write-name! out context name)
        (codec.surface-ast-write-string! out path)]
      [(DefDispatch meta name variants)
        (codec.surface-ast-write-i64! out 15)
        (surface-ast-write-decl-meta! out context meta)
        (codec.surface-ast-write-name! out context name)
        (surface-ast-write-dispatch-variant-list! out context (& variants))]
      [(Test name body metadata span)
        (codec.surface-ast-write-i64! out 16)
        (codec.surface-ast-write-name! out context name)
        (codec.surface-ast-write-i64! out body)
        (surface-ast-write-test-metadata! out metadata)
        (codec.surface-ast-write-span! out span)]
      [(Unsafe inner)
        (codec.surface-ast-write-i64! out 17)
        (surface-ast-write-decl! out context (& (deref inner)) (+ depth 1))])))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (surface-ast-write-decl-list!
    [out : (&mut out byte_buf_core.ByteBufBuilder)]
    [context : (&mut context codec.SurfaceAstWriteContext)]
    [decls : (& ast.AstDeclList)]
    [depth : i64])
    (:cold) : unit
    (let
      [count : i64 decls.len]
      (codec.surface-ast-write-i64! out count)
      (for [index (iterator.range 0 count)]
        (surface-ast-write-decl!
          out
          context
          (& (array-ref decls.slots (+ decls.offset index)))
          depth)))))

(define (surface-ast-read-decl!
  [reader : (&mut reader codec.SurfaceAstReader)]
  [depth : i64])
  (:cold) : ast.AstDecl
  (unless
    (codec.surface-ast-reader-check-depth! reader depth)
    (return (Module 0)))
  (let
    [tag : i64 (codec.surface-ast-read-i64! reader)]
    (cond
      [(= tag 0) (Module (codec.surface-ast-read-name! reader))]
      [(= tag 1)
        (ModuleBody
          (codec.surface-ast-read-name! reader)
          (box (surface-ast-read-decl-list! reader (+ depth 1))))]
      [(= tag 2)
        (Def
          (surface-ast-read-decl-meta! reader)
          (codec.surface-ast-read-name! reader)
          (codec.surface-ast-read-maybe-type! reader)
          (codec.surface-ast-read-i64! reader))]
      [(= tag 3)
        (DefFn
          (surface-ast-read-decl-meta! reader)
          (codec.surface-ast-read-name! reader)
          (expr_codec.surface-ast-read-param-list! reader)
          (codec.surface-ast-read-type! reader)
          (codec.surface-ast-read-i64! reader)
          (surface-ast-read-fn-metadata! reader))]
      [(= tag 4)
        (DefMacro
          (surface-ast-read-decl-meta! reader)
          (codec.surface-ast-read-name! reader)
          (surface-ast-read-macro-param-list! reader)
          (codec.surface-ast-read-type! reader)
          (codec.surface-ast-read-i64! reader))]
      [(= tag 5)
        (Extern
          (surface-ast-read-decl-meta! reader)
          (codec.surface-ast-read-name! reader)
          (surface-ast-read-extern-kind! reader)
          (box (surface-ast-read-extern-metadata! reader))
          (codec.surface-ast-read-type! reader))]
      [(= tag 6)
        (DefEnum
          (surface-ast-read-decl-meta! reader)
          (codec.surface-ast-read-name! reader)
          (surface-ast-read-enum-cleanup! reader)
          (surface-ast-read-variant-def-list! reader))]
      [(= tag 7)
        (DefEnumLifetimes
          (surface-ast-read-decl-meta! reader)
          (codec.surface-ast-read-name! reader)
          (codec.surface-ast-read-lifetime-list! reader)
          (surface-ast-read-enum-cleanup! reader)
          (surface-ast-read-variant-def-list! reader))]
      [(= tag 8)
        (let
          [meta : ast.AstDeclMeta (surface-ast-read-decl-meta! reader)]
          [name : i64 (codec.surface-ast-read-name! reader)]
          [repr : ast.AstStructRepr (surface-ast-read-struct-repr! reader)]
          [cleanup : ast.AstStructCleanup
            (surface-ast-read-struct-cleanup! reader)]
          [markers : i64 (ast.ast-decl-meta-markers (& meta))]
          [fields : ast.AstFieldDefList
            (surface-ast-read-field-def-list! reader (&mut markers))]
          (surface-ast-check-field-aligns! reader (& repr) (& fields))
          (ast.ast-decl-with-aggregate-markers
            (DefStruct meta name repr cleanup fields)
            markers))]
      [(= tag 9)
        (let
          [meta : ast.AstDeclMeta (surface-ast-read-decl-meta! reader)]
          [name : i64 (codec.surface-ast-read-name! reader)]
          [lifetimes : ast.AstLifetimeList
            (codec.surface-ast-read-lifetime-list! reader)]
          [repr : ast.AstStructRepr (surface-ast-read-struct-repr! reader)]
          [cleanup : ast.AstStructCleanup
            (surface-ast-read-struct-cleanup! reader)]
          [markers : i64 (ast.ast-decl-meta-markers (& meta))]
          [fields : ast.AstFieldDefList
            (surface-ast-read-field-def-list! reader (&mut markers))]
          (surface-ast-check-field-aligns! reader (& repr) (& fields))
          (ast.ast-decl-with-aggregate-markers
            (DefStructLifetimes meta name lifetimes repr cleanup fields)
            markers))]
      [(= tag 10)
        (Import
          (surface-ast-read-decl-meta! reader)
          (surface-ast-read-import-spec! reader))]
      [(= tag 11)
        (IncludeStr
          (codec.surface-ast-read-name! reader)
          (codec.surface-ast-read-string! reader))]
      [(= tag 12)
        (IncludeStrComptime
          (codec.surface-ast-read-name! reader)
          (codec.surface-ast-read-string! reader))]
      [(= tag 13)
        (IncludeStrLzss
          (codec.surface-ast-read-name! reader)
          (codec.surface-ast-read-string! reader))]
      [(= tag 14)
        (IncludeBin
          (codec.surface-ast-read-name! reader)
          (codec.surface-ast-read-string! reader))]
      [(= tag 15)
        (DefDispatch
          (surface-ast-read-decl-meta! reader)
          (codec.surface-ast-read-name! reader)
          (surface-ast-read-dispatch-variant-list! reader))]
      [(= tag 16)
        (Test
          (codec.surface-ast-read-name! reader)
          (codec.surface-ast-read-i64! reader)
          (surface-ast-read-test-metadata! reader)
          (codec.surface-ast-read-span! reader))]
      [(= tag 17) (Unsafe (box (surface-ast-read-decl! reader (+ depth 1))))]
      [else
        (codec.surface-ast-reader-fail!
          reader
          "surface ast: invalid declaration tag")
        (Module (codec.surface-ast-read-name! reader))])))

(define (surface-ast-read-decl-list!
  [reader : (&mut reader codec.SurfaceAstReader)]
  [depth : i64])
  (:cold) : ast.AstDeclList
  (let
    [count : i64 (codec.surface-ast-read-count! reader)]
    [slots : (__tl_dyn-array ast.AstDecl) (__tl_make-array ast.AstDecl count)]
    (for [index (iterator.range 0 count)]
      (set! (array-ref slots index) (surface-ast-read-decl! reader depth)))
    (ast.AstDeclList slots 0 count true)))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (surface-ast-write-paths!
    [out : (&mut out byte_buf_core.ByteBufBuilder)]
    [context : (&mut context codec.SurfaceAstWriteContext)]
    [paths : (& ast.AstDeclPathList)])
    (:cold) : unit
    (let
      [count : i64 (ast.ast-decl-path-list-len paths)]
      (codec.surface-ast-write-i64! out count)
      (for [index (iterator.range 0 count)]
        (codec.surface-ast-write-string!
          out
          (ast.ast-array-shared-view paths.slots (+ paths.offset index)))
        (codec.surface-ast-write-name!
          out
          context
          (array-ref paths.owner-ids (+ paths.offset index)))
        (codec.surface-ast-write-name!
          out
          context
          (ast.ast-decl-path-list-provenance-id paths index 0))))))

(define (surface-ast-read-paths!
  [reader : (&mut reader codec.SurfaceAstReader)])
  (:cold) : ast.AstDeclPathList
  (let
    [count : i64 (codec.surface-ast-read-count! reader)]
    [slots : (__tl_dyn-array String) (__tl_make-array String count)]
    [owners : (__tl_dyn-array i64) (__tl_make-array i64 (* count 2))]
    (for [index (iterator.range 0 count)]
      (set! (array-ref slots index) (codec.surface-ast-read-string! reader))
      (set! (array-ref owners index) (codec.surface-ast-read-name! reader))
      (set!
        (array-ref owners (+ count index))
        (codec.surface-ast-read-name! reader)))
    (ast.AstDeclPathList slots owners 0 count true)))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (surface-ast-write-modules!
    [out : (&mut out byte_buf_core.ByteBufBuilder)]
    [context : (&mut context codec.SurfaceAstWriteContext)]
    [modules : (& modules ast.AstDeclModuleList)])
    (:cold) : unit
    (let
      [count : i64 (ast.ast-decl-module-list-len modules)]
      (codec.surface-ast-write-i64! out count)
      (for [index (iterator.range 0 count)]
        (codec.surface-ast-write-name!
          out
          context
          (array-ref modules.slots (+ modules.offset index)))))))

(define (surface-ast-read-modules!
  [reader : (&mut reader codec.SurfaceAstReader)])
  (:cold) : ast.AstDeclModuleList
  (let
    [count : i64 (codec.surface-ast-read-count! reader)]
    [slots : (__tl_dyn-array i64) (__tl_make-array i64 count)]
    (for [index (iterator.range 0 count)]
      (set! (array-ref slots index) (codec.surface-ast-read-name! reader)))
    (ast.AstDeclModuleList slots 0 count true)))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (surface-ast-write-seen!
    [out : (&mut out byte_buf_core.ByteBufBuilder)]
    [context : (&mut context codec.SurfaceAstWriteContext)]
    [seen : sym_i64_env.SymI64Env])
    (:cold) : unit
    (let
      [cursor : sym_i64_env.SymI64Env seen]
      (while true
        (match (sym_i64_env.sym-i64-view cursor)
          [(SymI64ViewNil)
            (codec.surface-ast-write-i64! out 0)
            (return unit)]
          [(SymI64ViewBind key _ rest)
            (codec.surface-ast-write-i64! out 1)
            (codec.surface-ast-write-name! out context key)
            ;; A set in the artifact: holders are this load's source ids.
            (codec.surface-ast-write-i64! out 1)
            (set! cursor rest)]))
      unit)))

(define (surface-ast-read-seen! [reader : (&mut reader codec.SurfaceAstReader)])
  (:cold) : sym_i64_env.SymI64Env
  (let
    [tag : i64 (codec.surface-ast-read-i64! reader)]
    (cond
      [(= tag 0) (sym_i64_env.sym-i64-empty)]
      [(= tag 1)
        (let
          [key : i64 (codec.surface-ast-read-name! reader)]
          [value : i64 (codec.surface-ast-read-i64! reader)]
          [rest : sym_i64_env.SymI64Env (surface-ast-read-seen! reader)]
          (sym_i64_env.sym-i64-bind-id rest key value))]
      [else
        (codec.surface-ast-reader-fail!
          reader
          "surface ast: invalid seen-set list")
        (sym_i64_env.sym-i64-empty)])))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (surface-ast-write-compacted!
    [out : (&mut out byte_buf_core.ByteBufBuilder)]
    [context : (&mut context codec.SurfaceAstWriteContext)]
    [program : (& ast.AstProgram)]
    [paths : (& ast.AstDeclPathList)]
    [modules : (& modules ast.AstDeclModuleList)]
    [seen : sym_i64_env.SymI64Env]
    [pools : ast.AstNodePoolContext])
    (:cold) : unit
    (set!
      context.type-bases
      (ast.ast-node-pool-context-type-segment-bases (& pools)))
    (let
      [type-count : i64 (ast.ast-node-pool-context-type-len pools)]
      [expr-count : i64 (ast.ast-node-pool-context-expr-len pools)]
      (codec.surface-ast-write-i64! out surface-ast-magic)
      (codec.surface-ast-write-i64! out surface-ast-schema-version)
      (codec.surface-ast-write-i64! out context.identity-count)
      (codec.surface-ast-write-i64! out type-count)
      (codec.surface-ast-write-i64! out expr-count)
      (for [index (iterator.range 0 type-count)]
        (codec.surface-ast-write-type!
          out
          context
          (& (ast.ast-node-pool-context-type-get pools index))))
      (surface-ast-write-expr-provenance! out pools expr-count)
      (for [index (iterator.range 0 expr-count)]
        (expr_codec.surface-ast-write-expr!
          out
          context
          (& (ast.ast-node-pool-context-expr-get pools index))))
      (match program
        [(Program decls)
          (surface-ast-write-decl-list! out context (& (deref decls)) 0)])
      (surface-ast-write-paths! out context paths)
      (surface-ast-write-modules! out context modules)
      (surface-ast-write-seen! out context seen))))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (surface-ast-encode-with-context!
    [context : (&mut context codec.SurfaceAstWriteContext)]
    [decls : (& ast.AstDeclList)]
    [paths : (& ast.AstDeclPathList)]
    [modules : (& modules ast.AstDeclModuleList)]
    [seen : sym_i64_env.SymI64Env]
    [source-pools : ast.AstNodePoolContext])
    (:cold) : ResultSurfaceAstBytes
    (let
      [surface-arena : arena.Arena (arena.make)]
      [selecting? : bool (> (array-length context.selection) 0)]
      [dest-pools : ast.AstNodePoolContext
        (ast.ast-node-pool-context-new-with-capacities-in-arena
          (if selecting?
            0
            (ast.ast-node-pool-context-expr-len source-pools))
          (if selecting?
            0
            (ast.ast-node-pool-context-type-len source-pools))
          (arena.raw-handle surface-arena))]
      [compaction : ast.AstProgramCompaction
        (ast.ast-program-compact-with-pools
          source-pools
          dest-pools
          (&
            (ast.ast-program
              (owned_view.compiler-owned-reference-shared-view decls)))
          false)]
      [out : byte_buf_core.ByteBufBuilder (byte_buf_core.byte-buf-builder-new)]
      (match compaction
        [(AstProgramCompaction compacted-program compacted-pools)
          (surface-ast-write-compacted!
            (&mut out)
            context
            (& compacted-program)
            paths
            modules
            seen
            compacted-pools)])
      (let
        [bytes : (__tl_dyn-array u8)
          (byte_buf_core.byte-buf-builder-finish-array (& out))]
        (ast.ast-node-pool-context-destroy-storage! dest-pools)
        (arena.destroy-safe! surface-arena)
        (cond
          [(codec.surface-ast-write-valid? context) (Ok bytes)]
          [context.nesting-limit?
            (Err (codec.surface-ast-nesting-limit-message))]
          [else
            (Err
              (surface-ast-invalid-identity-message
                (cis.InternStructuralSessionHandle
                  context.structural-session.address)
                (codec.surface-ast-write-invalid-name context)))])))))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (surface-ast-encode
    [structural-session : cis.InternStructuralSessionHandle]
    [decls : (& ast.AstDeclList)]
    [paths : (& ast.AstDeclPathList)]
    [modules : (& ast.AstDeclModuleList)]
    [seen : sym_i64_env.SymI64Env]
    [source-pools : ast.AstNodePoolContext]
    [source-identity-count : i64]
    [identity-count : i64])
    (:cold) : ResultSurfaceAstBytes
    (let
      [context : codec.SurfaceAstWriteContext
        (codec.surface-ast-write-context-new
          structural-session
          source-identity-count
          identity-count)]
      (surface-ast-encode-with-context!
        (&mut context)
        decls
        paths
        modules
        seen
        source-pools))))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (defenum ResultSelectedSurfaceAstBytes
    (:must-use)
    (Ok (__tl_dyn-array u8) (__tl_dyn-array u8))
    (Err String)))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  (define (surface-ast-encode-selected
    [key : surface_identity.SurfaceIdentityKey]
    [structural-session : cis.InternStructuralSessionHandle]
    [decls : (& ast.AstDeclList)]
    [paths : (& ast.AstDeclPathList)]
    [modules : (& modules ast.AstDeclModuleList)]
    [source-pools : ast.AstNodePoolContext])
    (:cold) : ResultSelectedSurfaceAstBytes
    (let
      [source-count : i64 (ci.intern-pool-len)]
      [context : codec.SurfaceAstWriteContext
        (codec.surface-ast-write-context-new
          structural-session
          source-count
          (+ source-count (ci.intern-generated-count)))]
      (set!
        context.selection
        (__tl_make-array (surface_identity.surface-identity-selection-new)))
      (let
        [bytes : (__tl_dyn-array u8)
          (try
            (surface-ast-encode-with-context!
              (&mut context)
              decls
              paths
              modules
              (sym_i64_env.sym-i64-empty)
              source-pools))]
        [selected : surface_identity.SurfaceIdentityPayload
          (try
            (surface_identity.surface-identity-capture-selected!
              key
              (&mut (array-ref context.selection 0))
              source-count))]
        [identity-bytes : (__tl_dyn-array u8)
          (try (surface_identity.surface-identity-encode (& selected)))]
        (set!
          context.identity-count
          (+
            (array-length selected.source-names)
            (array-length selected.generated)))
        ;; The header starts with magic, schema, and identity count.
        (byte_le.set-u64! (&mut bytes) 16 context.identity-count)
        (codec.surface-ast-relocate-names! (&mut context) (&mut bytes))
        (Ok identity-bytes bytes)))))

(cfg
  (any compiler-surface-producer compiler-build-identity embedded-stdlib-tlci)
  ;; Ascending ids, each followed by its own views in application order.
  ;; Expansion frames derive a child's views when pushed.
  (define (surface-ast-write-expr-provenance!
    [out : (&mut out byte_buf_core.ByteBufBuilder)]
    [pools : ast.AstNodePoolContext]
    [expr-count : i64])
    (:cold) : unit
    (let
      [count : i64 0]
      (for [index (iterator.range 0 expr-count)]
        (when
          (> (ast.ast-node-pool-context-expr-span-view-count (& pools) index) 0)
          (+= count 1)))
      (codec.surface-ast-write-i64! out count)
      (for [index (iterator.range 0 expr-count)]
        (let
          [views : i64
            (ast.ast-node-pool-context-expr-span-view-count (& pools) index)]
          (when
            (> views 0)
            (codec.surface-ast-write-i64! out index)
            (codec.surface-ast-write-i64! out views)
            (for [at (iterator.range 0 views)]
              (codec.surface-ast-write-span!
                out
                (ast.ast-node-pool-context-expr-span-view-at (& pools) index at)))))))))

(define (surface-ast-read-expr-provenance!
  [reader : (&mut reader codec.SurfaceAstReader)])
  (:cold) : ast.AstExprOwnProvenance
  (let
    [count : i64 (codec.surface-ast-read-count! reader)]
    (when
      (or
        (= count 0)
        (not (byte_reader.available? (& reader.cursor) (* count 32))))
      (codec.surface-ast-reader-fail!
        reader
        "surface ast: invalid source view count")
      (return (Own (ast.ast-source-span 0 0 0 0))))
    (let
      [located : ast.AstSourceSpan (codec.surface-ast-read-span! reader)]
      (cond
        [(= count 1) (Own located)]
        [(= count 2)
          (let
            [view : ast.AstSourceSpan (codec.surface-ast-read-span! reader)]
            (when
              (ast.ast-source-span-eq? located view)
              (codec.surface-ast-reader-fail!
                reader
                "surface ast: repeated source view"))
            (View located view))]
        [else
          (let
            [spans : (__tl_dyn-array ast.AstSourceSpan)
              (__tl_make-array ast.AstSourceSpan count)]
            (set! (array-ref spans 0) located)
            (for [at (iterator.range 1 count)]
              (let
                [span : ast.AstSourceSpan (codec.surface-ast-read-span! reader)]
                (when
                  (ast.ast-source-span-eq? (array-ref spans (- at 1)) span)
                  (codec.surface-ast-reader-fail!
                    reader
                    "surface ast: repeated source view")
                  (return (Own located)))
                (set! (array-ref spans at) span)))
            (Many spans))]))))

(define (surface-ast-decode-pools!
  [reader : (&mut reader codec.SurfaceAstReader)]
  [pools : ast.AstNodePoolContext]
  [type-count : i64]
  [expr-count : i64])
  (:cold) : unit
  (ast.ast-node-pool-context-reset-to! pools 0 0)
  (set! reader.type-pool pools.type-pool)
  (for [index (iterator.range 0 type-count)]
    (let
      [new-id : i64
        (ast.ast-node-pool-context-type-push
          pools
          (codec.surface-ast-read-type! reader))]
      (if (= new-id index)
        unit
        (codec.surface-ast-reader-fail!
          reader
          "surface ast: non-canonical serialized type pool"))))
  (let
    [provenance-count : i64 (codec.surface-ast-read-count! reader)]
    [_bound : unit
      (when
        (or
          (> provenance-count expr-count)
          (not
            (byte_reader.available? (& reader.cursor) (* provenance-count 48))))
        (codec.surface-ast-reader-fail!
          reader
          "surface ast: invalid provenance count")
        (return unit))]
    [provenance-ids : (__tl_dyn-array i64)
      (__tl_make-array i64 provenance-count)]
    [provenance : (__tl_dyn-array ast.AstExprOwnProvenance)
      (__tl_make-array ast.AstExprOwnProvenance provenance-count)]
    [previous : i64 -1]
    (for [entry (iterator.range 0 provenance-count)]
      (let
        [id : i64 (codec.surface-ast-read-i64! reader)]
        (when
          (or (<= id previous) (>= id expr-count))
          (codec.surface-ast-reader-fail!
            reader
            "surface ast: non-canonical expression provenance")
          (return unit))
        (set! (array-ref provenance-ids entry) id)
        (set!
          (array-ref provenance entry)
          (surface-ast-read-expr-provenance! reader))
        (unless (codec.surface-ast-reader-valid? reader) (return unit))
        (set! previous id)))
    (let
      [next : i64 0]
      (for [index (iterator.range 0 expr-count)]
        (let
          [new-id : i64
            (ast.ast-node-pool-context-expr-push
              pools
              (expr_codec.surface-ast-read-expr! reader))]
          (if (= new-id index)
            (when
              (and
                (< next provenance-count)
                (= (array-ref provenance-ids next) index))
              (ast.ast-node-pool-context-expr-attach-provenance!
                (& pools)
                index
                (& (array-ref provenance next)))
              (+= next 1))
            (codec.surface-ast-reader-fail!
              reader
              "surface ast: non-canonical serialized expression pool")))))))

(define (surface-ast-decode
  [bytes : (& (__tl_dyn-array u8))]
  [structural-session : cis.InternStructuralSessionHandle]
  [identity-remap : (& (__tl_dyn-array i64))]
  [pools : ast.AstNodePoolContext])
  (:cold) : ResultSurfaceAstHydration
  (let
    [byte-count : i64 (array-length bytes)]
    [expected-identity-count : i64 (array-length identity-remap)]
    [reader : codec.SurfaceAstReader
      (codec.surface-ast-reader-new
        bytes
        structural-session
        (owned_view.compiler-owned-reference-shared-view identity-remap))]
    [magic : i64 (codec.surface-ast-read-i64! (&mut reader))]
    [schema : i64 (codec.surface-ast-read-i64! (&mut reader))]
    [identity-count : i64 (codec.surface-ast-read-i64! (&mut reader))]
    [type-count : i64 (codec.surface-ast-read-count! (&mut reader))]
    [expr-count : i64 (codec.surface-ast-read-count! (&mut reader))]
    (when
      (>
        (+ type-count expr-count)
        (/ (- byte-count (codec.surface-ast-reader-offset (& reader))) 8))
      (return (Err "surface ast: node count exceeds remaining payload")))
    (if (or
      (not (= magic surface-ast-magic))
      (not (= schema surface-ast-schema-version))
      (not (= identity-count expected-identity-count)))
      (Err "surface ast: bad magic, schema, or identity binding")
      (begin
        (surface-ast-decode-pools! (&mut reader) pools type-count expr-count)
        (let
          [decls : ast.AstDeclList
            (surface-ast-read-decl-list! (&mut reader) 0)]
          [paths : ast.AstDeclPathList (surface-ast-read-paths! (&mut reader))]
          [modules : ast.AstDeclModuleList
            (surface-ast-read-modules! (&mut reader))]
          [seen : sym_i64_env.SymI64Env (surface-ast-read-seen! (&mut reader))]
          [_c-signatures : unit
            (codec.surface-ast-validate-c-function-signatures!
              (&mut reader)
              pools)]
          (cond
            [(codec.surface-ast-reader-limit? (& reader))
              (Limit (codec.surface-ast-reader-message (& reader)))]
            [(not (codec.surface-ast-reader-valid? (& reader)))
              (Err (codec.surface-ast-reader-message (& reader)))]
            [(not (= (codec.surface-ast-reader-offset (& reader)) byte-count))
              (Err "surface ast: trailing payload bytes")]
            [(or
                (not
                  (=
                    (ast.ast-decl-list-len (& decls))
                    (ast.ast-decl-path-list-len (& paths))))
                (not
                  (=
                    (ast.ast-decl-list-len (& decls))
                    (ast.ast-decl-module-list-len (& modules)))))
              (Err "surface ast: declaration provenance lists are misaligned")]
            [else (Ok (SurfaceAstHydration decls paths modules seen pools))]))))))