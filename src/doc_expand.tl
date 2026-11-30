;; doc_expand.tl - Expansion-aware generated-module docs.
(import stdlib.iterator)
(import compiler_owned_view as owned_view)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.string)
(import source_text_core as source_text)
(import stdlib.vector)
(import sym_i64_env)
(import (vector.vector String) as doc_svec)
(import doc_render)
(import doc_extract)
(import (vector.vector doc_render.DocModule core) as doc_module_vec)
(import (vector.vector doc_extract.DocItem core) as doc_item_vec)
(import compiler_load)
(import compiler_ast_types as ast)
(import compiler_diagnostic as cdiag)
(import compiler_intern as ci)
(import compiler_intern_state as cis)
(import compiler_parse_core as parser)
(import compiler_typecheck_core as tc)
(import compiler_typecheck_api)

(define (doc-cat2 [a : String] [b : String])
  (:cold) : String
  (str_cat.str-cat a b ""))

(define (doc-cat3 [a : String] [b : String] [c : String])
  (:cold) : String
  (str_cat.str-cat a b c))

(define (doc-cat4 [a : String] [b : String] [c : String] [d : String])
  (:cold) : String
  (str_cat.str-cat a b c d ""))

(define (doc-cat5
  [a : String]
  [b : String]
  [c : String]
  [d : String]
  [e : String])
  (:cold) : String
  (str_cat.str-cat a b c d e))

(define (doc-cat6
  [a : String]
  [b : String]
  [c : String]
  [d : String]
  [e : String]
  [f : String])
  (:cold) : String
  (str_cat.str-cat a b c d e f ""))

(defenum DocMaybeItem
  (No)
  (Some doc_extract.DocItem))

(import (vector.vector String core) as doc_import_form_vec)

(defstruct DocImportFormScan
  (forms doc_import_form_vec.Vec)
  (has-macro bool))

(defstruct DocMacroImportExample
  (alias String)
  (form String))

(import (vector.vector DocMacroImportExample core) as doc_macro_import_example_vec)

(defstruct DocGeneratedTargetExample
  (target String)
  (form String))

(import (vector.vector DocGeneratedTargetExample core) as doc_generated_target_example_vec)

(defenum ResultDocExpandedModules
  (Ok doc_module_vec.Vec)
  (Err (Box cdiag.CompilerDiagnostic)))

(defstruct DocExampleDiagnostic
  (diagnostic (Box cdiag.CompilerDiagnostic))
  (path String)
  (source String))

(defenum DocSourceError
  (ReadError String)
  (ExpansionError DocExampleDiagnostic))

(defenum ResultDocSourceExpansion
  (Ok doc_module_vec.Vec)
  (Err DocSourceError))

;; Compact, immutable view of the pool/interner owners needed while rendering
;; expanded declarations. Keeping these handles explicit prevents a nested or
;; interleaved compile from redirecting documentation reads through the active
;; compatibility globals.
(defstruct DocExpandContext
  (expr-segment-bases i64)
  (type-segment-bases i64)
  (source-names ci.InternSourceNameSessionHandle))

(define (doc-expand-context-from-pools-and-intern-state
  [pools : (& pools ast.AstNodePoolContext)]
  [intern-state : (& intern-state ci.InternCompatState)])
  (:cold) : DocExpandContext
  (doc-expand-context-from-pools-and-source-names
    pools
    (ci.intern-source-name-session-handle-from-state intern-state)))

(define (doc-expand-context-from-pools-and-source-names
  [pools : (& pools ast.AstNodePoolContext)]
  [source-names : ci.InternSourceNameSessionHandle])
  (:cold) : DocExpandContext
  (DocExpandContext
    (ast.ast-node-pool-context-expr-segment-bases pools)
    (ast.ast-node-pool-context-type-segment-bases pools)
    source-names))

(define (doc-expand-source-name [ctx : DocExpandContext] [id : i64])
  (:cold) : String
  (ci.intern-source-name-session-handle-str ctx.source-names id))

(define (doc-expand-structural-name
  [ctx : DocExpandContext]
  [session : cis.InternStructuralSessionHandle]
  [name-id : i64])
  (:cold) : String
  (match (cis.intern-structural-session-record-for-raw session name-id)
    [(Some record)
      (cond
        [(and
            (= record.kind (ci.intern-structural-kind-macro-global))
            (>= record.left-id 0)
            (<= record.left-id 3))
          (doc-expand-source-name ctx record.right-id)]
        [(and
            (= record.kind (ci.intern-structural-kind-macro-local))
            (=
              (cis.intern-structural-session-record-kind-for-structural-or
                session
                record.left-id
                -1)
              (ci.intern-structural-kind-macro-definition)))
          (doc-expand-source-name ctx record.right-id)]
        [(= record.kind (ci.intern-structural-kind-pair))
          (let
            [cached : String
              (cis.intern-structural-session-composite-rendered-name-unchecked
                session
                name-id)]
            (if (> (string.string-length cached) 0)
              cached
              (cis.intern-structural-session-composite-rendered-name-record-unchecked!
                session
                name-id
                (doc-cat3
                  (doc-expand-name-text ctx record.left-id)
                  "/"
                  (doc-expand-name-text ctx record.right-id)))))]
        [(= record.kind (ci.intern-structural-kind-triple))
          (let
            [cached : String
              (cis.intern-structural-session-composite-rendered-name-unchecked
                session
                name-id)]
            (if (> (string.string-length cached) 0)
              cached
              (cis.intern-structural-session-composite-rendered-name-record-unchecked!
                session
                name-id
                (doc-cat5
                  (doc-expand-name-text ctx record.left-id)
                  "/"
                  (doc-expand-name-text ctx record.middle-id)
                  "."
                  (doc-expand-name-text ctx record.right-id)))))]
        [else (doc-cat3 "<structural-id:" (string.int->string name-id) ">")])]
    [(No) (doc-cat3 "<structural-id:" (string.int->string name-id) ">")]))

(define (doc-expand-name-text [ctx : DocExpandContext] [name-id : i64])
  (:cold) : String
  (let
    [session : cis.InternStructuralSessionHandle
      (cis.intern-structural-session-handle-from-source-names ctx.source-names)]
    [source-id : i64
      (cis.intern-structural-session-syntax-source-name-id-or
        session
        name-id
        -1)]
    (cond
      [(>= source-id 0) (doc-expand-source-name ctx source-id)]
      [(>= name-id (ci.intern-structural-key-base))
        (doc-expand-structural-name ctx session name-id)]
      [else (doc-cat3 "<id:" (string.int->string name-id) ">")])))

(define (doc-import-form-list-mut-contains-from?
  [forms : (&mut forms doc_import_form_vec.Vec)]
  [form : (& form str)])
  (:cold) : bool
  (let
    [view : (& forms (Slice String)) (doc_import_form_vec.view forms)]
    (for [index (iterator.range 0 (doc_import_form_vec.len forms))]
      (when (string.eq (& (array-ref view index)) form) (return true))))
  false)

(define (doc-import-form-list-mut-contains?
  [forms : (&mut forms doc_import_form_vec.Vec)]
  [form : (& form str)])
  (:cold) : bool
  (doc-import-form-list-mut-contains-from? forms form))

(define (doc-import-form-list-push-unique!
  [forms : (&mut forms doc_import_form_vec.Vec)]
  [form : String])
  (:cold) : unit
  (if (doc-import-form-list-mut-contains? forms form)
    unit
    (doc_import_form_vec.push-ref! forms form)))

(define (doc-import-form-list-source-from
  [forms : (& forms doc_import_form_vec.Vec)]
  [index : i64]
  [count : i64])
  (:cold) : String
  (if (>= index count)
    ""
    (let
      [view : (& forms (Slice String)) (doc_import_form_vec.view forms)]
      (doc-cat3
        (string.copy (& (array-ref view index)))
        "\n"
        (doc-import-form-list-source-from forms (+ index 1) count)))))

(define (doc-import-form-list-source [forms : doc_import_form_vec.Vec])
  (:cold) : String
  (doc-import-form-list-source-from forms 0 (doc_import_form_vec.len (& forms))))

(define (doc-import-alias-string
  [ctx : DocExpandContext]
  [alias : ast.AstMaybeImportAlias])
  (:cold) : String
  (match alias
    [(Some name) (doc-expand-source-name ctx name)]
    [(No) ""]))

(define (doc-symbol-text [ctx : DocExpandContext] [name-id : i64])
  (:cold) : String
  (doc-expand-name-text ctx name-id))

(define (doc-ast-type-id-source [ctx : DocExpandContext] [ty-id : i64])
  (:cold) : String
  (doc-ast-type-source
    ctx
    (ast.ast-type-segment-bases-get ctx.type-segment-bases ty-id)))

(define (doc-ast-type-list-source-from
  [ctx : DocExpandContext]
  [types : (& types ast.AstTypeList)]
  [index : i64]
  [count : i64])
  (:cold) : String
  (if (>= index count)
    ""
    (doc-cat3
      (if (= index 0)
        ""
        " ")
      (doc-ast-type-id-source ctx (ast.ast-type-list-get (& types) index 0))
      (doc-ast-type-list-source-from ctx types (+ index 1) count))))

(define (doc-ast-type-list-source
  [ctx : DocExpandContext]
  [types : ast.AstTypeList])
  (:cold) : String
  (doc-ast-type-list-source-from ctx types 0 (ast.ast-type-list-len (& types))))

(define (doc-ast-lifetime-list-source-from
  [ctx : DocExpandContext]
  [lifetimes : (& lifetimes ast.AstLifetimeList)]
  [index : i64]
  [count : i64])
  (:cold) : String
  (if (>= index count)
    ""
    (doc-cat3
      (if (= index 0)
        ""
        " ")
      (doc-symbol-text
        ctx
        (ast.ast-lifetime-list-get lifetimes index (ast.ast-lifetime-fallback)))
      (doc-ast-lifetime-list-source-from ctx lifetimes (+ index 1) count))))

(define (doc-ast-lifetime-list-source
  [ctx : DocExpandContext]
  [lifetimes : ast.AstLifetimeList])
  (:cold) : String
  (let
    [count : i64 (ast.ast-lifetime-list-len (& lifetimes))]
    (if (= count 0)
      ""
      (doc-cat3
        " (:lifetimes "
        (doc-ast-lifetime-list-source-from ctx (& lifetimes) 0 count)
        ")"))))

(define (doc-ast-type-source [ctx : DocExpandContext] [ty : ast.AstType])
  (:cold) : String
  (match ty
    [(I64) "i64"]
    [(I32) "i32"]
    [(I16) "i16"]
    [(I8) "i8"]
    [(U64) "u64"]
    [(U32) "u32"]
    [(U16) "u16"]
    [(U8) "u8"]
    [(F64) "f64"]
    [(F32) "f32"]
    [(Bool) "bool"]
    [(Char) "char"]
    [(String) "String"]
    [(Str) "str"]
    [(Bytes) "bytes"]
    [(Unit) "unit"]
    [(Never) "never"]
    [(Expr) "Expr"]
    [(ExprList) "ExprList"]
    [(Func args-box ret)
      (doc-cat5
        "(-> "
        (doc-ast-type-list-source ctx (deref args-box))
        " "
        (doc-ast-type-id-source ctx ret)
        ")")]
    [(CFunc signature mode)
      (doc-cat5
        "(CFunc "
        (ast.ast-c-function-mode-name mode)
        " "
        (doc-ast-type-id-source ctx signature)
        ")")]
    [(Tuple elems-box)
      (doc-cat3 "(Tuple " (doc-ast-type-list-source ctx (deref elems-box)) ")")]
    [(Array elem size)
      (doc-cat5
        "(Array "
        (doc-ast-type-id-source ctx elem)
        " "
        (string.int->string size)
        ")")]
    [(DynArray elem)
      (doc-cat3 "(__tl_dyn-array " (doc-ast-type-id-source ctx elem) ")")]
    [(Slice elem) (doc-cat3 "(Slice " (doc-ast-type-id-source ctx elem) ")")]
    [(Box elem) (doc-cat3 "(Box " (doc-ast-type-id-source ctx elem) ")")]
    [(Region region elem)
      (doc-cat5
        "(Region "
        (doc-symbol-text ctx region)
        " "
        (doc-ast-type-id-source ctx elem)
        ")")]
    [(Invalidate lifetime elem)
      (doc-cat5
        "(:invalidate "
        (doc-symbol-text ctx lifetime)
        " "
        (doc-ast-type-id-source ctx elem)
        ")")]
    [(Ref lifetime elem)
      (doc-cat5
        "(& "
        (doc-symbol-text ctx lifetime)
        " "
        (doc-ast-type-id-source ctx elem)
        ")")]
    [(MutRef lifetime elem)
      (doc-cat5
        "(&mut "
        (doc-symbol-text ctx lifetime)
        " "
        (doc-ast-type-id-source ctx elem)
        ")")]
    [(or (Enum name) (Struct name) (Var name)) (doc-symbol-text ctx name)]
    [(or (EnumArgs name args) (StructArgs name args) (VarArgs name args))
      (let
        [lifetimes : ast.AstLifetimeList (deref args)]
        (doc-cat5
          "("
          (doc-symbol-text ctx name)
          " "
          (doc-ast-lifetime-list-source-from
            ctx
            (& lifetimes)
            0
            (ast.ast-lifetime-list-len (& lifetimes)))
          ")"))]
    [(Ptr elem) (doc-cat3 "(Ptr " (doc-ast-type-id-source ctx elem) ")")]
    [(MutPtr elem) (doc-cat3 "(MutPtr " (doc-ast-type-id-source ctx elem) ")")]))

(define (doc-expand-escape-string-loop
  [text : (& text str)]
  [index : i64]
  [count : i64]
  [out : String])
  (:cold) : String
  (if (>= index count)
    out
    (let
      [c : char (string.string-ref text index)]
      [code : i64 (cast c : i64)]
      [piece : String
        (cond
          [(= code 34) "\\\""]
          [(= code 92) "\\\\"]
          [else (string.substring text index 1)])]
      (doc-expand-escape-string-loop
        text
        (+ index 1)
        count
        (doc-cat2 out piece)))))

(define (doc-expand-escape-string [text : String])
  (:cold) : String
  (doc-expand-escape-string-loop text 0 (string.string-length text) ""))

(define (doc-ast-literal-source [ctx : DocExpandContext] [lit : ast.AstLiteral])
  (:cold) : String
  (match (owned_view.compiler-owned-shared-view lit)
    [(Int _ _) (ast.ast-lit-int-text lit)]
    [(Float text) text]
    [(Bool value)
      (if value
        "true"
        "false")]
    [(Char _) "'?'"]
    [(String string-id)
      (doc-cat3
        "\""
        (doc-expand-escape-string (doc-expand-source-name ctx string-id))
        "\"")]
    [(Unit) "unit"]))

(define (doc-ast-expr-list-source-from
  [ctx : DocExpandContext]
  [exprs : (& exprs ast.AstExprList)]
  [index : i64]
  [count : i64])
  (:cold) : String
  (if (>= index count)
    ""
    (doc-cat3
      " "
      (doc-ast-expr-source ctx (ast.ast-expr-list-get (& exprs) index 0))
      (doc-ast-expr-list-source-from ctx exprs (+ index 1) count))))

(define (doc-ast-expr-list-source
  [ctx : DocExpandContext]
  [exprs : ast.AstExprList])
  (:cold) : String
  (doc-ast-expr-list-source-from ctx exprs 0 (ast.ast-expr-list-len (& exprs))))

(define (doc-ast-expr-source [ctx : DocExpandContext] [expr-id : i64])
  (:cold) : String
  (match (ast.ast-expr-unspan-with-segment-bases
    ctx.expr-segment-bases
    (& (ast.ast-expr-segment-bases-get ctx.expr-segment-bases expr-id)))
    [(Literal lit) (doc-ast-literal-source ctx lit)]
    [(Var name) (doc-expand-source-name ctx name)]
    [(Call callee args)
      (doc-cat4
        "("
        (doc-ast-expr-source ctx callee)
        (doc-ast-expr-list-source ctx args)
        ")")]
    [(TypeLiteral ty-id)
      (doc-cat3 "(type " (doc-ast-type-id-source ctx ty-id) ")")]
    [(Ann inner _) (doc-ast-expr-source ctx inner)]
    [_ "..."]))

(define (doc-macro-import-example-fallback)
  (:cold) : DocMacroImportExample
  (DocMacroImportExample "" ""))

(define (doc-macro-import-example-push!
  [examples : (&mut examples doc_macro_import_example_vec.Vec)]
  [alias : String]
  [form : String])
  (:cold) : unit
  (doc_macro_import_example_vec.push-ref!
    examples
    (DocMacroImportExample alias form)))

(define (doc-macro-import-example-find-from
  [examples : (& examples doc_macro_import_example_vec.Vec)]
  [alias : String]
  [index : i64])
  (:cold) : String
  (if (< index 0)
    ""
    (let
      [view : (& examples (Slice DocMacroImportExample))
        (doc_macro_import_example_vec.view examples)]
      [example : (& examples DocMacroImportExample) (& (array-ref view index))]
      (if (string.eq (& example.alias) alias)
        (string.copy (& example.form))
        (doc-macro-import-example-find-from examples alias (- index 1))))))

(define (doc-macro-import-example-find
  [examples : (& examples doc_macro_import_example_vec.Vec)]
  [alias : String])
  (:cold) : String
  (doc-macro-import-example-find-from
    (& examples)
    alias
    (- (doc_macro_import_example_vec.len (& examples)) 1)))

(define (doc-macro-import-form
  [ctx : DocExpandContext]
  [call-id : i64]
  [alias : ast.AstMaybeImportAlias])
  (:cold) : String
  (match alias
    [(Some name)
      (doc-cat5
        "(import "
        (doc-ast-expr-source ctx call-id)
        " as "
        (doc-expand-source-name ctx name)
        ")")]
    [(No) (doc-cat3 "(import " (doc-ast-expr-source ctx call-id) ")")]))

(define (doc-macro-import-examples-from-decl
  [ctx : DocExpandContext]
  [decl : ast.AstDecl]
  [examples : (&mut examples doc_macro_import_example_vec.Vec)])
  (:cold) : unit
  (match decl
    [(Import decl-meta (Spec kind _ _ alias _))
      (match kind
        [(Macro call-id _)
          (doc-macro-import-example-push!
            examples
            (doc-import-alias-string ctx alias)
            (doc-macro-import-form ctx call-id alias))]
        [_ unit])]
    [(Unsafe inner-box)
      (doc-macro-import-examples-from-decl ctx (deref inner-box) examples)]
    [(ModuleBody _ body-box)
      (doc-macro-import-examples-from-decls-into ctx (deref body-box) examples)]
    [_ unit]))

(define (doc-macro-import-examples-from-decls-into
  [ctx : DocExpandContext]
  [decls : ast.AstDeclList]
  [examples : (&mut examples doc_macro_import_example_vec.Vec)])
  (:cold) : unit
  (match (ast.ast-decl-list-step decls)
    [(Nil) unit]
    [(Cons decl rest)
      (doc-macro-import-examples-from-decl ctx decl examples)
      (doc-macro-import-examples-from-decls-into ctx rest examples)]))

(define (doc-macro-import-examples-from-decls
  [ctx : DocExpandContext]
  [decls : ast.AstDeclList])
  (:cold) : doc_macro_import_example_vec.Vec
  (let
    [examples : doc_macro_import_example_vec.Vec
      (doc_macro_import_example_vec.new)]
    (doc-macro-import-examples-from-decls-into ctx decls (&mut examples))
    examples))

(define (doc-generated-target-example-fallback)
  (:cold) : DocGeneratedTargetExample
  (DocGeneratedTargetExample "" ""))

(define (doc-generated-target-example-find-from
  [examples : (& examples doc_generated_target_example_vec.Vec)]
  [target : (& target str)]
  [count : i64])
  (:cold) : String
  (let
    [view : (& examples (Slice DocGeneratedTargetExample))
      (doc_generated_target_example_vec.view examples)]
    (for [index (iterator.range 0 count)]
      (let
        [example : (& examples DocGeneratedTargetExample)
          (& (array-ref view index))]
        (when
          (string.eq (& example.target) target)
          (return (string.copy (& example.form)))))))
  "")

(define (doc-generated-target-example-find
  [examples : (& examples doc_generated_target_example_vec.Vec)]
  [target : (& target str)])
  (:cold) : String
  (doc-generated-target-example-find-from
    examples
    target
    (doc_generated_target_example_vec.len examples)))

(define (doc-generated-target-example-mut-find-from
  [examples : (&mut examples doc_generated_target_example_vec.Vec)]
  [target : (& target str)])
  (:cold) : String
  (for [index (iterator.range 0 examples.len)]
    (let
      [example : DocGeneratedTargetExample
        (owned_view.compiler-owned-array-element-shared-view
          examples.slots
          index)]
      (when (string.eq example.target target) (return example.form))))
  "")

(define (doc-generated-target-example-mut-find
  [examples : (&mut examples doc_generated_target_example_vec.Vec)]
  [target : (& target str)])
  (:cold) : String
  (doc-generated-target-example-mut-find-from examples target))

(define (doc-generated-target-example-add!
  [examples : (&mut examples doc_generated_target_example_vec.Vec)]
  [target : String]
  [form : String])
  (:cold) : unit
  (if (or
    (= (string.string-length target) 0)
    (= (string.string-length form) 0)
    (>
      (string.string-length
        (doc-generated-target-example-mut-find examples target))
      0))
    unit
    (doc_generated_target_example_vec.push-ref!
      examples
      (DocGeneratedTargetExample target form))))

(define (doc-generated-target-examples-from-decl
  [ctx : DocExpandContext]
  [decl : ast.AstDecl]
  [macro-examples : (& macro-examples doc_macro_import_example_vec.Vec)]
  [targets : (&mut targets doc_generated_target_example_vec.Vec)])
  (:cold) : unit
  (match decl
    [(Import decl-meta (Spec kind _ expected alias _))
      (match kind
        [(Module)
          (match expected
            [(Some target-module)
              (let
                [form : String
                  (doc-macro-import-example-find
                    macro-examples
                    (doc-import-alias-string ctx alias))]
                (doc-generated-target-example-add!
                  targets
                  (doc-expand-source-name ctx target-module)
                  form))]
            [(No) unit])]
        [_ unit])]
    [(Unsafe inner-box)
      (doc-generated-target-examples-from-decl
        ctx
        (deref inner-box)
        macro-examples
        targets)]
    [(ModuleBody _ body-box)
      (doc-generated-target-examples-from-decls-into
        ctx
        (deref body-box)
        macro-examples
        targets)]
    [_ unit]))

(define (doc-generated-target-examples-from-decls-into
  [ctx : DocExpandContext]
  [decls : ast.AstDeclList]
  [macro-examples : (& macro-examples doc_macro_import_example_vec.Vec)]
  [targets : (&mut targets doc_generated_target_example_vec.Vec)])
  (:cold) : unit
  (match (ast.ast-decl-list-step decls)
    [(Nil) unit]
    [(Cons decl rest)
      (doc-generated-target-examples-from-decl ctx decl macro-examples targets)
      (doc-generated-target-examples-from-decls-into
        ctx
        rest
        macro-examples
        targets)]))

(define (doc-generated-target-examples-from-decls
  [ctx : DocExpandContext]
  [decls : ast.AstDeclList]
  [macro-examples : doc_macro_import_example_vec.Vec])
  (:cold) : doc_generated_target_example_vec.Vec
  (let
    [targets : doc_generated_target_example_vec.Vec
      (doc_generated_target_example_vec.new)]
    (doc-generated-target-examples-from-decls-into
      ctx
      decls
      macro-examples
      (&mut targets))
    targets))

(define (doc-ast-maybe-type-source
  [ctx : DocExpandContext]
  [maybe-ty : ast.AstMaybeType])
  (:cold) : String
  (match maybe-ty
    [(No) ""]
    [(Some ty) (doc-cat2 " : " (doc-ast-type-source ctx ty))]))

(define (doc-ast-param-source [ctx : DocExpandContext] [param : ast.AstParam])
  (:cold) : String
  (match param
    [(Param name ty _)
      (doc-cat5
        "["
        (doc-expand-source-name ctx name)
        " : "
        (doc-ast-type-source ctx ty)
        "]")]))

(define (doc-ast-param-list-source-from
  [ctx : DocExpandContext]
  [params : (& params ast.AstParamList)]
  [index : i64]
  [count : i64])
  (:cold) : String
  (if (>= index count)
    ""
    (doc-cat3
      " "
      (doc-ast-param-source
        ctx
        (ast.ast-param-list-get
          (& params)
          index
          (ast.AstParam.Param 0 (Unit) false)))
      (doc-ast-param-list-source-from ctx params (+ index 1) count))))

(define (doc-ast-param-list-source
  [ctx : DocExpandContext]
  [params : ast.AstParamList])
  (:cold) : String
  (doc-ast-param-list-source-from
    ctx
    params
    0
    (ast.ast-param-list-len (& params))))

(define (doc-ast-macro-type-kind-items-source-from
  [ctx : DocExpandContext]
  [kinds : (& kinds ast.AstMacroTypeKindList)]
  [index : i64])
  (:cold) : String
  (if (>= index (ast.ast-macro-type-kind-list-len kinds))
    ""
    (doc-cat3
      " "
      (doc-expand-source-name
        ctx
        (ast.ast-macro-type-kind-list-get kinds index 0))
      (doc-ast-macro-type-kind-items-source-from ctx kinds (+ index 1)))))

(define (doc-ast-macro-type-kind-constraint-source
  [ctx : DocExpandContext]
  [kinds : (& kinds ast.AstMacroTypeKindList)])
  (:cold) : String
  (if (ast.ast-macro-type-kind-list-empty? kinds)
    ""
    (doc-cat3
      " (:kind"
      (doc-ast-macro-type-kind-items-source-from ctx kinds 0)
      ")")))

(define (doc-ast-macro-param-source
  [ctx : DocExpandContext]
  [param : ast.AstMacroParam])
  (:cold) : String
  (match param
    [(Param name ty _ type-kinds)
      (doc-cat6
        "["
        (doc-expand-source-name ctx name)
        " : "
        (doc-ast-type-source ctx ty)
        (doc-ast-macro-type-kind-constraint-source ctx (& type-kinds))
        "]")]))

(define (doc-ast-macro-param-list-source-from
  [ctx : DocExpandContext]
  [params : (& params ast.AstMacroParamList)]
  [index : i64]
  [count : i64])
  (:cold) : String
  (if (>= index count)
    ""
    (doc-cat3
      " "
      (doc-ast-macro-param-source
        ctx
        (ast.ast-macro-param-list-get
          (& params)
          index
          (ast.ast-macro-param-fallback)))
      (doc-ast-macro-param-list-source-from ctx params (+ index 1) count))))

(define (doc-ast-macro-param-list-source
  [ctx : DocExpandContext]
  [params : ast.AstMacroParamList])
  (:cold) : String
  (doc-ast-macro-param-list-source-from
    ctx
    params
    0
    (ast.ast-macro-param-list-len (& params))))

;; A declared `(:align N)` is layout metadata, so generated signatures keep it.
(define (doc-ast-declared-align-source [align : i64])
  (:cold) : String
  (if (= align 0)
    ""
    (doc-cat3 " (:align " (string.int->string align) ")")))

(define (doc-ast-field-source
  [ctx : DocExpandContext]
  [field : ast.AstFieldDef]
  [align : i64])
  (:cold) : String
  (let
    [opacity : String
      (if (ast.ast-field-def-opaque? (& field))
        " (:opaque)"
        "")]
    (match field
      [(Def name ty _ _)
        (doc-cat5
          "\n  ("
          (doc-expand-source-name ctx (ci.intern-syntax-id-value name))
          " "
          (doc-ast-type-source ctx ty)
          (doc-cat3 (doc-ast-declared-align-source align) opacity ")"))])))

;; `(:repr c)` and the struct's declared alignment, in the canonical metadata
;; order after `:lifetimes`.
(define (doc-ast-struct-repr-source [repr : (& repr ast.AstStructRepr)])
  (:cold) : String
  (if (ast.ast-struct-repr-c? repr)
    (doc-cat2
      " (:repr c)"
      (doc-ast-declared-align-source (ast.ast-struct-repr-declared-align repr)))
    ""))

(define (doc-ast-field-list-source-from
  [ctx : DocExpandContext]
  [repr : (& repr ast.AstStructRepr)]
  [fields : (& fields ast.AstFieldDefList)]
  [index : i64]
  [count : i64])
  (:cold) : String
  (if (>= index count)
    ""
    (doc-cat2
      (doc-ast-field-source
        ctx
        (ast.ast-field-def-list-get
          (& fields)
          index
          (ast.ast-field-def-fallback))
        (ast.ast-struct-repr-field-declared-align repr index))
      (doc-ast-field-list-source-from ctx repr fields (+ index 1) count))))

(define (doc-ast-field-list-source
  [ctx : DocExpandContext]
  [repr : (& repr ast.AstStructRepr)]
  [fields : ast.AstFieldDefList])
  (:cold) : String
  (doc-ast-field-list-source-from
    ctx
    repr
    (& fields)
    0
    (ast.ast-field-def-list-len (& fields))))

(define (doc-ast-variant-payload-source-from
  [ctx : DocExpandContext]
  [fields : (& fields ast.AstTypeList)]
  [index : i64]
  [count : i64])
  (:cold) : String
  (if (>= index count)
    ""
    (doc-cat3
      " "
      (doc-ast-type-id-source ctx (ast.ast-type-list-get (& fields) index 0))
      (doc-ast-variant-payload-source-from ctx fields (+ index 1) count))))

(define (doc-ast-variant-source
  [ctx : DocExpandContext]
  [variant : ast.AstVariantDef])
  (:cold) : String
  (match variant
    [(Def name fields _)
      (doc-cat4
        "\n  ("
        (doc-expand-source-name ctx name)
        (doc-ast-variant-payload-source-from
          ctx
          fields
          0
          (ast.ast-type-list-len (& fields)))
        ")")]))

(define (doc-ast-variant-list-source-from
  [ctx : DocExpandContext]
  [variants : (& variants ast.AstVariantDefList)]
  [index : i64]
  [count : i64])
  (:cold) : String
  (if (>= index count)
    ""
    (doc-cat2
      (doc-ast-variant-source
        ctx
        (ast.ast-variant-def-list-get
          (& variants)
          index
          (ast.AstVariantDef.Def
            0
            (ast.ast-type-list-new)
            (ast.ast-variant-payload-cleanup-list-new))))
      (doc-ast-variant-list-source-from ctx variants (+ index 1) count))))

(define (doc-ast-variant-list-source
  [ctx : DocExpandContext]
  [variants : ast.AstVariantDefList])
  (:cold) : String
  (doc-ast-variant-list-source-from
    ctx
    variants
    0
    (ast.ast-variant-def-list-len (& variants))))

(define (doc-ast-define-signature
  [ctx : DocExpandContext]
  [name : i64]
  [maybe-ty : ast.AstMaybeType])
  (:cold) : String
  (doc-cat4
    "(define "
    (doc-expand-source-name ctx name)
    (doc-ast-maybe-type-source ctx maybe-ty)
    " ...)"))

(define (doc-ast-function-signature
  [ctx : DocExpandContext]
  [name : i64]
  [params : ast.AstParamList]
  [ret : ast.AstType]
  [cold? : bool])
  (:cold) : String
  (str_cat.str-cat
    "(define ("
    (doc-expand-source-name ctx name)
    (doc-ast-param-list-source ctx params)
    ")"
    (if cold?
      " (:cold)"
      "")
    " : "
    (doc-ast-type-source ctx ret)
    " ...)"))

(define (doc-ast-macro-signature
  [ctx : DocExpandContext]
  [name : i64]
  [params : ast.AstMacroParamList]
  [ret : ast.AstType])
  (:cold) : String
  (doc-cat6
    "(defmacro ("
    (doc-expand-source-name ctx name)
    (doc-ast-macro-param-list-source ctx params)
    ") : "
    (doc-ast-type-source ctx ret)
    " ...)"))

(define (doc-ast-struct-signature
  [ctx : DocExpandContext]
  [name : i64]
  [lifetimes : String]
  [repr : ast.AstStructRepr]
  [fields : ast.AstFieldDefList])
  (:cold) : String
  (doc-cat5
    "(defstruct "
    (doc-expand-source-name ctx name)
    (doc-cat2 lifetimes (doc-ast-struct-repr-source (& repr)))
    (doc-ast-field-list-source ctx (& repr) fields)
    ")"))

(define (doc-ast-enum-signature
  [ctx : DocExpandContext]
  [name : i64]
  [lifetimes : String]
  [variants : ast.AstVariantDefList])
  (:cold) : String
  (doc-cat5
    "(defenum "
    (doc-expand-source-name ctx name)
    lifetimes
    (doc-ast-variant-list-source ctx variants)
    ")"))

(define (doc-ast-extern-signature
  [ctx : DocExpandContext]
  [name : i64]
  [ty : ast.AstType])
  (:cold) : String
  (doc-cat5
    "(extern "
    (doc-expand-source-name ctx name)
    " : "
    (doc-ast-type-source ctx ty)
    ")"))

(define (doc-ast-decl-item [ctx : DocExpandContext] [decl : ast.AstDecl])
  (:cold) : DocMaybeItem
  (let
    [opacity : String
      (if (ast.ast-decl-opaque? (& decl))
        " (:opaque)"
        "")]
    (match decl
      [(Def decl-meta name maybe-ty _)
        (Some
          (Item
            (Define)
            (doc-expand-source-name ctx name)
            ""
            (doc-ast-define-signature ctx name maybe-ty)
            0))]
      [(DefFn decl-meta name params ret _ _)
        (Some
          (Item
            (Function)
            (doc-expand-source-name ctx name)
            ""
            (doc-ast-function-signature
              ctx
              name
              params
              ret
              (ast.ast-decl-meta-cold? (& decl-meta)))
            0))]
      [(DefMacro decl-meta name params ret _)
        (Some
          (Item
            (DefMacro)
            (doc-expand-source-name ctx name)
            ""
            (doc-ast-macro-signature ctx name params ret)
            0))]
      [(Extern decl-meta name _ _ ty)
        (Some
          (Item
            (Extern)
            (doc-expand-source-name ctx name)
            ""
            (doc-ast-extern-signature ctx name ty)
            0))]
      [(DefEnum decl-meta name _ variants)
        (Some
          (Item
            (DefEnum)
            (doc-expand-source-name ctx name)
            ""
            (doc-ast-enum-signature ctx name opacity variants)
            0))]
      [(DefEnumLifetimes decl-meta name lifetimes _ variants)
        (Some
          (Item
            (DefEnum)
            (doc-expand-source-name ctx name)
            ""
            (doc-ast-enum-signature
              ctx
              name
              (doc-cat2 (doc-ast-lifetime-list-source ctx lifetimes) opacity)
              variants)
            0))]
      [(DefStruct decl-meta name repr _ fields)
        (Some
          (Item
            (DefStruct)
            (doc-expand-source-name ctx name)
            ""
            (doc-ast-struct-signature ctx name opacity repr fields)
            0))]
      [(DefStructLifetimes decl-meta name lifetimes repr _ fields)
        (Some
          (Item
            (DefStruct)
            (doc-expand-source-name ctx name)
            ""
            (doc-ast-struct-signature
              ctx
              name
              (doc-cat2 (doc-ast-lifetime-list-source ctx lifetimes) opacity)
              repr
              fields)
            0))]
      [(Unsafe inner-box) (doc-ast-decl-item ctx (deref inner-box))]
      [_ (No)])))

(define (doc-ast-generated-decl-item
  [ctx : DocExpandContext]
  [decl : ast.AstDecl])
  (:cold) : DocMaybeItem
  (match (ast.ast-decl-generated-meta decl)
    [(Some _ _ _ _) (doc-ast-decl-item ctx decl)]
    [(No) (No)]))

(define (doc-generated-import-item [form : String])
  (:cold) : doc_extract.DocItem
  (Item
    (GeneratedImport)
    "import"
    "Concrete generated-module import that produced this API."
    form
    0))

(define (doc-generated-copy-items
  [out : (&mut out doc_item_vec.Vec)]
  [items : doc_item_vec.Vec]
  [index : i64]
  [count : i64])
  (:cold) : unit
  (unless
    (>= index count)
    (doc_item_vec.push-ref! out (doc_extract.doc-item-list-ref items index))
    (doc-generated-copy-items out items (+ index 1) count)))

(define (doc-generated-module-items [form : String] [items : doc_item_vec.Vec])
  (:cold) : doc_item_vec.Vec
  (let
    [count : i64 (doc_extract.doc-item-list-count items)]
    [out : doc_item_vec.Vec (doc_item_vec.with-capacity (+ count 1))]
    (doc_item_vec.push-ref! (&mut out) (doc-generated-import-item form))
    (doc-generated-copy-items (&mut out) items 0 count)
    out))

(define (doc-generated-flush-module!
  [module-name : String]
  [items : doc_item_vec.Vec]
  [has-generated : bool]
  [targets : (& targets doc_generated_target_example_vec.Vec)]
  [modules : (&mut modules doc_module_vec.Vec)])
  (:cold) : unit
  (let
    [form : String (doc-generated-target-example-find (& targets) module-name)]
    (if (and
      has-generated
      (> (string.string-length module-name) 0)
      (> (string.string-length form) 0))
      (doc_module_vec.push-ref!
        modules
        (doc_render.DocModule.Module
          module-name
          (Extraction
            "Generated module API."
            (doc-generated-module-items form items))))
      unit)))

(define (doc-generated-modules-from-expanded-decls
  [ctx : DocExpandContext]
  [decls : ast.AstDeclList]
  [targets : doc_generated_target_example_vec.Vec])
  (:cold) : doc_module_vec.Vec
  (let
    [cursor : ast.AstDeclList decls]
    [current-module : String ""]
    [items : doc_item_vec.Vec (doc_item_vec.new)]
    [has-generated : bool false]
    [modules : doc_module_vec.Vec (doc_module_vec.new)]
    [done : bool false]
    (while (not done)
      (match (ast.ast-decl-list-step cursor)
        [(Nil)
          (doc-generated-flush-module!
            (owned_view.compiler-owned-shared-view current-module)
            (owned_view.compiler-owned-shared-view items)
            has-generated
            targets
            (&mut modules))
          (set! done true)]
        [(Cons decl rest)
          (match (owned_view.compiler-owned-shared-view decl)
            [(Module next-module)
              (doc-generated-flush-module!
                (owned_view.compiler-owned-shared-view current-module)
                (owned_view.compiler-owned-shared-view items)
                has-generated
                targets
                (&mut modules))
              (set!
                current-module
                (let
                  [source-id : i64
                    (cis.intern-structural-session-syntax-source-name-id-or
                      (cis.intern-structural-session-handle-from-source-names
                        ctx.source-names)
                      next-module
                      -1)]
                  (if (>= source-id 0)
                    (doc-expand-source-name ctx source-id)
                    "<structural-module>")))
              (set! items (doc_item_vec.new))
              (set! has-generated false)]
            [_
              (match (doc-ast-generated-decl-item ctx decl)
                [(Some item)
                  (doc_item_vec.push-ref! (&mut items) item)
                  (set! has-generated true)]
                [(No) unit])])
          (set! cursor rest)]))
    modules))

(define (doc-expanded-generated-modules-from-loaded-decls-with-state-and-pools-and-intern-state
  [load-state : compiler_load.CompilerLoadSessionState]
  [job-state : tc.TcJobState]
  [decls : ast.AstDeclList]
  [paths : ast.AstDeclPathList]
  [stdlib-roots : doc_svec.Vec]
  [pools : ast.AstNodePoolContext]
  [intern-state : ci.InternCompatState])
  (:cold) : ResultDocExpandedModules
  (let
    [ctx : DocExpandContext
      (doc-expand-context-from-pools-and-intern-state pools intern-state)]
    [macro-examples : doc_macro_import_example_vec.Vec
      (doc-macro-import-examples-from-decls
        ctx
        (owned_view.compiler-owned-shared-view decls))]
    (match (compiler_typecheck_api.typecheck-compiler-doc-expand-program-with-paths-and-load-state-and-job-state-and-pools-and-intern-state
      load-state
      job-state
      (ast.ast-program decls)
      paths
      stdlib-roots
      pools
      intern-state)
      [(Ok expanded _)
        (match expanded
          [(Program expanded-box)
            (let
              [expanded-decls : ast.AstDeclList
                (ast.ast-decl-list-box-shared-view expanded-box)]
              [targets : doc_generated_target_example_vec.Vec
                (doc-generated-target-examples-from-decls
                  ctx
                  (owned_view.compiler-owned-shared-view expanded-decls)
                  macro-examples)]
              (Ok
                (doc-generated-modules-from-expanded-decls
                  ctx
                  expanded-decls
                  targets)))])]
      [(Err diag) (Err diag)])))

(define (doc-expand-find-prefix
  [text : (& text str)]
  [prefix : String]
  [from : i64])
  (:cold) : i64
  (let
    [i : i64 from]
    [n : i64 (string.string-length text)]
    [found : i64 n]
    (while (and (< i n) (= found n))
      (if (string.is-string-prefix-at text prefix i)
        (set! found i)
        unit)
      (+= i 1))
    found))

(define (doc-expand-fence-line-start
  [text : (& text str)]
  [line-start : i64]
  [line-end : i64])
  (:cold) : i64
  (let
    [first : i64 (doc_extract.doc-first-nonspace text line-start line-end)]
    (if (string.is-string-prefix-at text "```" first)
      first
      line-end)))

(define (doc-expand-ignored-fence-line?
  [text : (& text str)]
  [line-start : i64]
  [line-end : i64])
  (:cold) : bool
  (let
    [fence : i64 (doc-expand-fence-line-start text line-start line-end)]
    (if (< fence line-end)
      (string.contains
        (string.substring text fence (- line-end fence))
        "test=ignore")
      false)))

(define (doc-expand-next-ignored-fence
  [text : (& text str)]
  [cursor : i64]
  [n : i64])
  (:cold) : i64
  (let
    [pos : i64 cursor]
    [found : i64 n]
    (while (and (< pos n) (= found n))
      (let
        [line-end : i64 (source_text.line-end text pos)]
        (if (doc-expand-ignored-fence-line? text pos line-end)
          (set! found pos)
          unit)
        (set! pos (source_text.next-line-start text line-end))))
    found))

(define (doc-expand-skip-fence [text : (& text str)] [cursor : i64] [n : i64])
  (:cold) : i64
  (let
    [open-end : i64 (source_text.line-end text cursor)]
    [pos : i64 (source_text.next-line-start text open-end)]
    [done : bool false]
    (while (and (< pos n) (not done))
      (let
        [line-end : i64 (source_text.line-end text pos)]
        (if (< (doc-expand-fence-line-start text pos line-end) line-end)
          (begin
            (set! pos (source_text.next-line-start text line-end))
            (set! done true))
          (set! pos (source_text.next-line-start text line-end)))))
    pos))

(define (doc-import-forms-from-doc-text [doc-text : (& doc-text str)])
  (:cold) : DocImportFormScan
  (let
    [cursor : i64 0]
    [n : i64 (string.string-length doc-text)]
    [forms : doc_import_form_vec.Vec (doc_import_form_vec.new)]
    [has-macro : bool false]
    (while (< cursor n)
      (let
        [ignored-fence : i64 (doc-expand-next-ignored-fence doc-text cursor n)]
        [start : i64 (doc-expand-find-prefix doc-text "(import " cursor)]
        (if (< ignored-fence start)
          (set! cursor (doc-expand-skip-fence doc-text ignored-fence n))
          (if (< start n)
            (let
              [end : i64 (doc_extract.doc-scan-form-end doc-text start n)]
              [form : String (string.substring doc-text start (- end start))]
              (doc-import-form-list-push-unique! (&mut forms) form)
              (if (string.is-string-prefix-at doc-text "(import (" start)
                (set! has-macro true)
                unit)
              (set! cursor end))
            (set! cursor n)))))
    (DocImportFormScan forms has-macro)))

(define (doc-expanded-example-source [forms : doc_import_form_vec.Vec])
  (:cold) : String
  (doc-cat2
    "(module typelisp.docs.generated_examples)\n"
    (doc-import-form-list-source forms)))

(define (doc-expanded-generated-modules-from-source-docs-with-state-and-pools-and-intern-state
  [load-state : compiler_load.CompilerLoadSessionState]
  [job-state : tc.TcJobState]
  [source-path : String]
  [docs : doc_extract.DocExtraction]
  [stdlib-roots : doc_svec.Vec]
  [pools : ast.AstNodePoolContext]
  [intern-state : ci.InternCompatState])
  (:cold) : ResultDocSourceExpansion
  (match docs
    [(Extraction module-doc _)
      (let
        [scan : DocImportFormScan (doc-import-forms-from-doc-text module-doc)]
        (if (not scan.has-macro)
          (Ok (doc_module_vec.new))
          (let
            [intern-state : ci.InternCompatState intern-state]
            (compiler_load.compiler-load-session-state-use-with-intern-state!
              load-state
              (owned_view.compiler-owned-shared-view intern-state))
            (unsafe
              (ast.ast-node-pool-context-install! pools))
            (ci.intern-compat-state-install! intern-state)
            (let
              [path : String (doc-cat2 source-path ".doc-examples.tl")]
              [source : String (doc-expanded-example-source scan.forms)]
              [loaded : compiler_load.ResultCompilerLoadWithPaths
                (compiler_load.compiler-load-source-with-paths-and-roots-expect-cfg-with-pools
                  (owned_view.compiler-owned-shared-view load-state)
                  (& path)
                  (& source)
                  (sym_i64_env.sym-i64-empty)
                  (& stdlib-roots)
                  No
                  (parser.compiler-cfg-empty)
                  pools)]
              ;; Preserve segments appended through the explicit loader and
              ;; publish that completed owner for legacy expansion readers.
              (unsafe
                (ast.ast-node-pool-context-install! pools))
              (ci.intern-compat-state-capture-from-globals! (&mut intern-state))
              (match (match loaded
                [(Ok decls paths _ _)
                  (doc-expanded-generated-modules-from-loaded-decls-with-state-and-pools-and-intern-state
                    load-state
                    job-state
                    decls
                    paths
                    stdlib-roots
                    pools
                    intern-state)]
                [(Err diag) (ResultDocExpandedModules.Err diag)])
                [(Ok modules) (Ok modules)]
                [(Err diag)
                  (Err (ExpansionError (DocExampleDiagnostic diag path source)))])))))]))