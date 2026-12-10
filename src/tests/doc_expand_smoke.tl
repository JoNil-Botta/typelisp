;; doc_expand_smoke.tl - Runnable smoke for generated-module docs.
(import stdlib.iterator)
(import doc_expand)
(import stdlib.io)
(import stdlib.string)
(import stdlib.str_cat_runtime as str_cat)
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
(import compiler_parse_core as parser)
(import compiler_typecheck_core as tc)
(import (vector.vector String core) as doc_import_form_vec)
(import (vector.vector doc_expand.DocMacroImportExample core) as doc_macro_import_example_vec)
(import (vector.vector doc_expand.DocGeneratedTargetExample core) as doc_generated_target_example_vec)

(define (doc-module-path [module : doc_render.DocModule]) : String
  (match module
    [(Module path _) path]))

(define (main) : i64
  (doc-expand-ignore-fence-smoke)
  (doc-expand-smoke))

(test
  doc-macro-type-kind-constraint-source
  (unless
    (let
      [parsed : parser.ResultAstProgram
        (parser.parse-ast-source
          "(defmacro (catalog [T : type (:kind i64 struct)]) : Module unit)")]
      [ctx : doc_expand.DocExpandContext
        (let
          [pools (ast.ast-node-pool-context-capture-active)]
          [intern-state (ci.intern-compat-state-capture-active)]
          (doc_expand.doc-expand-context-from-pools-and-intern-state
            pools
            intern-state))]
      (match parsed
        [(Ok (Program decls-box))
          (match (ast.ast-decl-list-step (deref decls-box))
            [(Cons (DefMacro decl-meta _ params _ _) rest)
              (and
                (match (ast.ast-decl-list-step rest)
                  [(Nil) true]
                  [_ false])
                (= (ast.ast-macro-param-list-len (& params)) 1)
                (string.eq
                  (doc_expand.doc-ast-macro-param-source
                    ctx
                    (ast.ast-macro-param-list-get
                      (& params)
                      0
                      (ast.ast-macro-param-fallback)))
                  "[T : type (:kind i64 struct)]"))]
            [_ false])]
        [(Err _) false]))
    (io.panic "doc-expand: macro type-kind constraint signature mismatch")))

(test
  doc-struct-declared-align-source
  (unless
    (let
      [parsed : parser.ResultAstProgram
        (parser.parse-ast-source
          "(defstruct Frame (:align 8) (:repr c) (id u32) (data (Array u8 8) (:align 8)))")]
      [ctx : doc_expand.DocExpandContext
        (let
          [pools (ast.ast-node-pool-context-capture-active)]
          [intern-state (ci.intern-compat-state-capture-active)]
          (doc_expand.doc-expand-context-from-pools-and-intern-state
            pools
            intern-state))]
      (match parsed
        [(Ok (Program decls-box))
          (match (ast.ast-decl-list-step (deref decls-box))
            [(Cons (DefStruct _ name repr _ fields) _)
              (string.eq
                (doc_expand.doc-ast-struct-signature ctx name "" repr fields)
                "(defstruct Frame (:repr c) (:align 8)\n  (id u32)\n  (data (Array u8 8) (:align 8)))")]
            [_ false])]
        [(Err _) false]))
    (io.panic "doc-expand: aligned struct signature mismatch")))

(test
  doc-generated-vector-growth-order
  (let
    [items : doc_item_vec.Vec (doc_item_vec.new)]
    [forms : doc_import_form_vec.Vec (doc_import_form_vec.new)]
    [macro-examples : doc_macro_import_example_vec.Vec
      (doc_macro_import_example_vec.new)]
    [targets : doc_generated_target_example_vec.Vec
      (doc_generated_target_example_vec.new)]
    [modules : doc_module_vec.Vec (doc_module_vec.new)]
    (for [index (iterator.range 0 6)]
      (doc_item_vec.push-ref!
        (&mut items)
        (doc_extract.DocItem.Item (Define) (string.int->string index) "" "" 0))
      (doc_import_form_vec.push-ref! (&mut forms) (string.int->string index))
      (doc_macro_import_example_vec.push-ref!
        (&mut macro-examples)
        (doc_expand.DocMacroImportExample "" (string.int->string index) ""))
      (doc_generated_target_example_vec.push-ref!
        (&mut targets)
        (doc_expand.DocGeneratedTargetExample (string.int->string index) ""))
      (doc_module_vec.push-ref!
        (&mut modules)
        (doc_render.DocModule.Module
          (string.int->string index)
          (doc_extract.doc-extraction-empty))))
    (unless
      (and
        (= (doc_extract.doc-item-list-count items) 6)
        (= (doc_import_form_vec.len (& forms)) 6)
        (= (doc_macro_import_example_vec.len (& macro-examples)) 6)
        (= (doc_generated_target_example_vec.len (& targets)) 6)
        (string.eq
          (doc_extract.doc-item-name (doc_extract.doc-item-list-ref items 0))
          "0")
        (string.eq
          (doc_extract.doc-item-name (doc_extract.doc-item-list-ref items 5))
          "5")
        (let
          [form-view : (& forms (Slice String))
            (doc_import_form_vec.view (& forms))]
          (and
            (string.eq (& (array-ref form-view 0)) "0")
            (string.eq (& (array-ref form-view 5)) "5")))
        (let
          [macro-view : (&
            macro-examples
            (Slice doc_expand.DocMacroImportExample))
            (doc_macro_import_example_vec.view (& macro-examples))]
          (string.eq (& (array-ref macro-view 5).alias) "5"))
        (let
          [target-view : (&
            targets
            (Slice doc_expand.DocGeneratedTargetExample))
            (doc_generated_target_example_vec.view (& targets))]
          (string.eq (& (array-ref target-view 5).target) "5"))
        (string.eq
          (doc-module-path (doc_render.doc-module-list-ref (& modules) 0))
          "0")
        (string.eq
          (doc-module-path (doc_render.doc-module-list-ref (& modules) 5))
          "5")
        (= (doc_module_vec.len (& modules)) 6))
      (io.panic "doc-expand: generated vector growth/order mismatch"))))

(test
  doc-expand-context-owner-isolation
  (let
    [home-intern : ci.InternCompatState (ci.intern-compat-state-capture-active)]
    [home-pools : ast.AstNodePoolContext
      (ast.ast-node-pool-context-capture-active)]
    [intern-a : ci.InternCompatState (ci.intern-compat-state-new)]
    [intern-b : ci.InternCompatState (ci.intern-compat-state-new)]
    [name-a : i64
      (ci.intern-compat-state-intern (&mut intern-a) "owner-a-name")]
    [name-b : i64
      (ci.intern-compat-state-intern (&mut intern-b) "decoy-b-name")]
    [pools-a : ast.AstNodePoolContext
      (ast.ast-node-pool-context-new-with-capacities 4 2)]
    [pools-b : ast.AstNodePoolContext
      (ast.ast-node-pool-context-new-with-capacities 4 2)]
    [type-a : i64 (ast.ast-node-pool-context-type-push pools-a (Struct name-a))]
    [type-b : i64 (ast.ast-node-pool-context-type-push pools-b (I64))]
    [expr-a : i64
      (ast.ast-node-pool-context-expr-push pools-a (TypeLiteral type-a))]
    [expr-b : i64
      (ast.ast-node-pool-context-expr-push
        pools-b
        (Literal (ast.ast-lit-int 99)))]
    [ctx-a : doc_expand.DocExpandContext
      (doc_expand.doc-expand-context-from-pools-and-intern-state
        pools-a
        intern-a)]
    [decoy-intern-before : i64 (ci.intern-compat-state-pool-len (& intern-b))]
    [decoy-exprs-before : i64 (ast.ast-node-pool-context-expr-len pools-b)]
    [decoy-types-before : i64 (ast.ast-node-pool-context-type-len pools-b)]
    [ok : bool false]
    (ci.intern-compat-state-install! intern-b)
    (unsafe
      (ast.ast-node-pool-context-install! pools-b))
    (set!
      ok
      (and
        (= name-a name-b)
        (= type-a type-b)
        (= expr-a expr-b)
        (string.eq
          (doc_expand.doc-ast-expr-source ctx-a expr-a)
          "(type owner-a-name)")
        (= (ci.intern-compat-state-pool-len (& intern-b)) decoy-intern-before)
        (= (ast.ast-node-pool-context-expr-len pools-b) decoy-exprs-before)
        (= (ast.ast-node-pool-context-type-len pools-b) decoy-types-before)
        (=
          (ci.intern-active-table-id)
          (ci.intern-compat-state-table-id (& intern-b)))
        (=
          (ast.ast-node-pool-active-expr-segment-bases)
          (ast.ast-node-pool-context-expr-segment-bases (& pools-b)))
        (=
          (ast.ast-node-pool-reader-type-segment-bases)
          (ast.ast-node-pool-context-type-segment-bases (& pools-b)))))
    (ci.intern-compat-state-install! home-intern)
    (unsafe
      (ast.ast-node-pool-context-install! home-pools))
    (ast.ast-node-pool-context-destroy-storage! pools-a)
    (ast.ast-node-pool-context-destroy-storage! pools-b)
    (unless
      ok
      (io.panic "doc-expand: explicit owner context followed active decoy"))))

;; Every generated section for `path` must list exactly `expected`: one
;; GeneratedImport signature per line, in first-seen order.
(define (doc-generated-sections-have-forms?
  [modules : (& modules doc_module_vec.Vec)]
  [path : (& path str)]
  [expected : (& expected str)]) : bool
  (let
    [sections : i64 0]
    [ok : bool true]
    (for [module (doc_module_vec.view modules)]
      (when
        (string.eq (doc-module-path (doc_render.doc-module-copy module)) path)
        (+= sections 1)
        (match (doc_render.doc-module-docs (doc_render.doc-module-copy module))
          [(Extraction _ items)
            (let
              [forms : String ""]
              (for [item (doc_item_vec.view (& items))]
                (match item
                  [(Item (GeneratedImport) _ _ signature _)
                    (set!
                      forms
                      (str_cat.str-cat
                        forms
                        (str_cat.str-cat (string.copy signature) "\n")))]
                  [_ unit]))
              (unless (string.eq (& forms) expected) (set! ok false)))])))
    (and ok (> sections 0))))

(define (doc-generated-target-pairs
  [targets : (& targets doc_generated_target_example_vec.Vec)]) : String
  (let
    [out : String ""]
    (for [example (doc_generated_target_example_vec.view targets)]
      (set!
        out
        (str_cat.str-cat
          out
          (str_cat.str-cat
            (str_cat.str-cat (string.copy (& example.target)) "=")
            (str_cat.str-cat (string.copy (& example.form)) ";")))))
    out))

;; Collection keeps every distinct (target, form) pair in first-seen order,
;; pairs a macro alias only with its own owner, and flushes every form.
(define (doc-generated-collection-smoke) : i64
  (let
    [targets : doc_generated_target_example_vec.Vec
      (doc_generated_target_example_vec.new)]
    [macro-examples : doc_macro_import_example_vec.Vec
      (doc_macro_import_example_vec.new)]
    [items : doc_item_vec.Vec (doc_item_vec.new)]
    [modules : doc_module_vec.Vec (doc_module_vec.new)]
    (doc_expand.doc-generated-target-example-add!
      (&mut targets)
      "g.i64"
      "(import (vector.vector i64) as ivec)")
    (doc_expand.doc-generated-target-example-add!
      (&mut targets)
      "g.i64"
      "(import (sort.vec i64) as isort)")
    (doc_expand.doc-generated-target-example-add!
      (&mut targets)
      "g.i64"
      "(import (vector.vector i64) as ivec)")
    (doc_expand.doc-generated-target-example-add!
      (&mut targets)
      "g.u8"
      "(import (vector.vector i64) as ivec)")
    (doc_expand.doc-generated-target-example-add!
      (&mut targets)
      ""
      "(import (vector.vector i64) as ivec)")
    (doc_expand.doc-generated-target-example-add! (&mut targets) "g.i64" "")
    (doc_macro_import_example_vec.push-ref!
      (&mut macro-examples)
      (doc_expand.DocMacroImportExample
        "m.a"
        "v"
        "(import (vector.vector i64) as v)"))
    (doc_macro_import_example_vec.push-ref!
      (&mut macro-examples)
      (doc_expand.DocMacroImportExample
        "m.b"
        "v"
        "(import (vector.vector u8) as v)"))
    (doc_item_vec.push-ref!
      (&mut items)
      (doc_extract.DocItem.Item (Function) "push!" "" "(define (push! ...))" 0))
    (doc_expand.doc-generated-flush-module!
      "g.i64"
      (& items)
      true
      (& targets)
      (&mut modules))
    (doc_expand.doc-generated-flush-module!
      "g.u8"
      (& items)
      false
      (& targets)
      (&mut modules))
    (doc_expand.doc-generated-flush-module!
      "g.none"
      (& items)
      true
      (& targets)
      (&mut modules))
    (if (and
      (string.eq
        (doc-generated-target-pairs (& targets))
        "g.i64=(import (vector.vector i64) as ivec);g.i64=(import (sort.vec i64) as isort);g.u8=(import (vector.vector i64) as ivec);")
      (string.eq
        (doc_expand.doc-macro-import-example-find (& macro-examples) "m.a" "v")
        "(import (vector.vector i64) as v)")
      (string.eq
        (doc_expand.doc-macro-import-example-find (& macro-examples) "m.b" "v")
        "(import (vector.vector u8) as v)")
      (string.eq
        (doc_expand.doc-macro-import-example-find (& macro-examples) "m.c" "v")
        "")
      (= (doc_module_vec.len (& modules)) 1)
      (doc-generated-sections-have-forms?
        (& modules)
        "g.i64"
        "(import (vector.vector i64) as ivec)\n(import (sort.vec i64) as isort)\n")
      (match (doc_render.doc-module-docs
        (doc_render.doc-module-list-ref (& modules) 0))
        [(Extraction _ flushed)
          (and
            (= (doc_extract.doc-item-list-count flushed) 3)
            (string.eq
              (doc_extract.doc-item-name
                (doc_extract.doc-item-list-ref flushed 2))
              "push!"))]))
      42
      (io.panic "doc-expand: generated import collection mismatch"))))

(define (doc-expand-smoke) : i64
  (let
    [roots : doc_svec.Vec (doc_svec.new)]
    (match (compiler_load.compiler-load-source-with-paths-and-roots
      "doc_expand_smoke.tl"
      "(module doc.generated.fixture)
(import stdlib.comptime)

(defmacro (boxmod [T : type]) : Module
  (let
    [module-name : comptime.Expr
      (comptime.expr-var \"doc.generated.fixture.box_i64\")]
    `(begin
      (module ,module-name)
      (defstruct Box
        (value ,T))
      (defenum Status
        (Empty)
        (Full ,T))
      (define (new [value : ,T]) : Box
        (Box value))
      (define (value [b : (& b Box)]) : ,T
        b.value))))

(defmacro (boxext [T : type]) : Module
  (let
    [module-name : comptime.Expr
      (comptime.expr-var \"doc.generated.fixture.box_i64\")]
    `(begin
      (module ,module-name)
      (define (twice [value : ,T]) : ,T
        (+ value value)))))

(import (boxmod i64) as ibox)
(import (boxext i64) as iboxext)
(import (boxmod i64) as ibox2)
(import (boxmod i64) as ibox)"
      (sym_i64_env.sym-i64-empty)
      (& roots))
      [(Ok decls paths _ _)
        (let
          [pools : ast.AstNodePoolContext
            (ast.ast-node-pool-context-capture-active)]
          [intern-state : ci.InternCompatState
            (ci.intern-compat-state-capture-active)]
          (match (doc_expand.doc-expanded-generated-modules-from-loaded-decls-with-state-and-pools-and-intern-state
            (compiler_load.compiler-load-serial-test-session-state)
            (tc.tc-serial-job-state)
            decls
            paths
            roots
            pools
            intern-state)
            [(Ok modules)
              (let
                [rendered : String
                  (doc_render.doc-render-module-graph-markdown modules)]
                (if (and
                  (string.contains rendered "doc.generated.fixture.box\\_i64")
                  (string.contains rendered "(import (boxmod i64) as ibox)")
                  (string.contains rendered "### Box")
                  (string.contains rendered "### Status")
                  (string.contains rendered "### new")
                  (string.contains rendered "### twice")
                  (doc-generated-sections-have-forms?
                    (& modules)
                    "doc.generated.fixture.box_i64"
                    "(import (boxmod i64) as ibox)\n(import (boxext i64) as iboxext)\n(import (boxmod i64) as ibox2)\n")
                  (= (doc-generated-collection-smoke) 42))
                  42
                  (io.panic "doc-expand: generated module docs smoke mismatch")))]
            [(Err diag)
              (io.panic
                (str_cat.str-cat
                  "doc-expand: expansion failed: "
                  (cdiag.compiler-diagnostic-render-tool-source (deref diag))))]))]
      [(Err diag)
        (io.panic
          (str_cat.str-cat
            "doc-expand: load failed: "
            (cdiag.compiler-diagnostic-render (deref diag))))])))

(define (doc-expand-ignore-fence-smoke) : i64
  (let
    [ignored : String
      "Before
```lisp test=ignore name=sketch
(import missing.format as fmt)
(import (serialize.serialize fmt Person) as person_ser)
```
After"]
    [active : String
      "```typelisp
(import stdlib.vector)
(import (vector.vector i64) as ivec)
```"]
    [ignored-scan : doc_expand.DocImportFormScan
      (doc_expand.doc-import-forms-from-doc-text ignored)]
    [active-scan : doc_expand.DocImportFormScan
      (doc_expand.doc-import-forms-from-doc-text active)]
    (if (and (not ignored-scan.has-macro) active-scan.has-macro)
      42
      (io.panic "doc-expand: ignored fence import scan mismatch"))))