;; doc_render_smoke.tl - Runnable golden smoke for doc_render.tl.
(import doc_render)
(import stdlib.io)
(import doc_extract)
(import stdlib.string)
(import stdlib.iterator)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.text_buf)
(import stdlib.vector)
(import (vector.vector doc_render.DocModule core) as doc_module_vec)
(import (vector.vector doc_extract.DocItem core) as doc_item_vec)

(define (main) : i64
  (doc-render-smoke))

(define (doc-render-smoke-expected) : String
  "# TypeLisp Documentation

Module docs with \\`code\\`, \\[links\\], &lt;tag&gt;, &amp; amp.

## Items

<a id=\"tl-answer\"></a>

### answer

Kind: define

```typelisp
(define answer : i64 42)
```

Global docs for answer.

<a id=\"tl-add-one\"></a>

### add-one

Kind: define-function

```typelisp
(define (add-one [x : i64]) : i64 (+ x 1))
```

Function docs with \\`tick\\` and \\[arg\\].

<a id=\"tl-host-log\"></a>

### host-log

Kind: extern

```typelisp
(extern (host-log [arg0 : String]) : unit)
```

Extern docs for host-log.

<a id=\"tl-MaybeNumber\"></a>

### MaybeNumber

Kind: defenum

```typelisp
(defenum MaybeNumber
  (No)
  (Some i64))
```

Enum docs mention variants.

<a id=\"tl-Point\"></a>

### Point

Kind: defstruct

```typelisp
(defstruct Point
  (x i64)
  (y i64))
```

Struct docs mention fields.

")

(define (doc-render-empty-expected) : String
  "# TypeLisp Documentation

_No module docs._

## Items

_No documented declarations._
")

;; Anchors are injective: letters, digits and `-` stay, every other byte is
;; `_` and two hex digits (the marker escapes itself), and item identities join
;; separately encoded fields with `.`, which a field never contains (#7776).
(define (doc-render-anchor-is?
  [text : (& text str)]
  [expected : (& expected str)]) : bool
  (string.eq (doc_render.doc-render-anchor text) expected))

(define (doc-render-anchor-table-ok?) : bool
  (and
    (doc-render-anchor-is? "ready?" "tl-ready_3f")
    (doc-render-anchor-is? "ready-63" "tl-ready-63")
    (doc-render-anchor-is? "a_b" "tl-a_5fb")
    (doc-render-anchor-is? "a_5fb" "tl-a_5f5fb")
    (doc-render-anchor-is? "a.b" "tl-a_2eb")
    (doc-render-anchor-is? "?!" "tl-_3f_21")
    (doc-render-anchor-is? "" "tl-")
    (doc-render-anchor-is?
      "Language Specification"
      "tl-Language_20Specification")
    (doc-render-anchor-is? "src/a.tl" "tl-src_2fa_2etl")
    (doc-render-anchor-is? "é" "tl-_c3_a9")
    (string.eq
      (doc_render.doc-render-identity-anchor "a.b" "define" "c")
      "tl-a_2eb.define.c")
    (string.eq
      (doc_render.doc-render-identity-anchor "a" "b.define" "c")
      "tl-a.b_2edefine.c")
    (string.eq
      (doc_render.doc-render-identity-anchor "m" "define-function" "")
      "tl-m.define-function.")))

(define (doc-render-distinct-names-ok?) : bool
  (let
    [rendered : String
      (doc_render.doc-render-markdown
        (doc_extract.doc-extract-source
          ";: Predicate.
(define (ready? [x : i64]) : bool (> x 0))

;: Escape-looking twin.
(define (ready-63 [x : i64]) : i64 x)"))]
    (and
      (string.contains rendered "<a id=\"tl-ready_3f\"></a>")
      (string.contains rendered "<a id=\"tl-ready-63\"></a>"))))

(define (doc-render-test-item
  [kind : doc_extract.DocItemKind]
  [name : (& name str)]
  [doc-text : (& doc-text str)]
  [signature : (& signature str)]) : doc_extract.DocItem
  (doc_extract.DocItem.Item
    kind
    (string.copy name)
    (string.copy doc-text)
    (string.copy signature)
    0))

(define (doc-render-test-module
  [path : (& path str)]
  [items : doc_item_vec.Vec]) : doc_render.DocModule
  (doc_render.DocModule.Module
    (string.copy path)
    (doc_extract.Extraction "Generated module API." items)))

;; `path{kind:name:signature|docs;...}` per module, in graph order.
(define (doc-render-graph-shape [modules : (& modules doc_module_vec.Vec)]) : String
  (let
    [out : text_buf.TextBuf (text_buf.empty)]
    (for [module (doc_module_vec.view modules)]
      (match module
        [(Module path docs)
          (match docs
            [(Extraction _ items)
              (text_buf.append! out (string.copy path))
              (text_buf.append! out "{")
              (for [item (doc_item_vec.view items)]
                (match item
                  [(Item kind name doc-text signature _)
                    (text_buf.append!
                      out
                      (str_cat.str-cat
                        (doc_extract.doc-kind-name kind)
                        ":"
                        (string.copy name)
                        ":"
                        (string.copy signature)
                        "|"
                        (string.copy doc-text)
                        ";"))]))
              (text_buf.append! out "}")])]))
    (text_buf.render out)))

;; Generated contributions to one module path merge into one section: first-seen
;; module and item order, import records ahead of declarations, equal identities
;; deduplicated, empty docs enriched, distinct paths kept apart.
(define (doc-render-consolidate-ok?) : bool
  (let
    [first : doc_item_vec.Vec (doc_item_vec.new)]
    [second : doc_item_vec.Vec (doc_item_vec.new)]
    [other : doc_item_vec.Vec (doc_item_vec.new)]
    [modules : doc_module_vec.Vec (doc_module_vec.new)]
    (doc_item_vec.push-ref!
      (&mut first)
      (doc-render-test-item (GeneratedImport) "import" "" "(import a)"))
    (doc_item_vec.push-ref!
      (&mut first)
      (doc-render-test-item (Function) "push!" "" "(define (push! ...))"))
    (doc_item_vec.push-ref!
      (&mut other)
      (doc-render-test-item (Function) "push!" "" "(define (push! ...))"))
    (doc_item_vec.push-ref!
      (&mut second)
      (doc-render-test-item (GeneratedImport) "import" "" "(import a)"))
    (doc_item_vec.push-ref!
      (&mut second)
      (doc-render-test-item (GeneratedImport) "import" "" "(import b)"))
    (doc_item_vec.push-ref!
      (&mut second)
      (doc-render-test-item (Function) "sort!" "" "(define (sort! ...))"))
    (doc_item_vec.push-ref!
      (&mut second)
      (doc-render-test-item (Function) "push!" "Pushes." "(define (push! ...))"))
    (doc_module_vec.push-ref!
      (&mut modules)
      (doc-render-test-module "g.i64" first))
    (doc_module_vec.push-ref!
      (&mut modules)
      (doc-render-test-module "g.u8" other))
    (doc_module_vec.push-ref!
      (&mut modules)
      (doc-render-test-module "g.i64" second))
    (match (doc_render.doc-module-list-consolidate (& modules))
      [(Ok merged)
        (and
          (string.eq
            (doc-render-graph-shape (& merged))
            "g.i64{generated-module-import:import:(import a)|;generated-module-import:import:(import b)|;define-function:push!:(define (push! ...))|Pushes.;define-function:sort!:(define (sort! ...))|;}g.u8{define-function:push!:(define (push! ...))|;}")
          (string.eq
            (doc_render.doc-render-module-graph-markdown merged)
            (match (doc_render.doc-module-list-consolidate (& modules))
              [(Ok again) (doc_render.doc-render-module-graph-markdown again)]
              [(Err _) ""])))]
      [(Err _) false])))

;; One `len` declaration of the generated module `g.i64`.
(define (doc-render-len-module
  [doc-text : (& doc-text str)]
  [result : (& result str)]) : doc_render.DocModule
  (let
    [items : doc_item_vec.Vec (doc_item_vec.new)]
    (doc_item_vec.push-ref!
      (&mut items)
      (doc-render-test-item
        (Function)
        "len"
        doc-text
        (&
          (str_cat.str-cat
            "(define (len [v : Vec]) : "
            (string.copy result)
            ")"))))
    (doc-render-test-module "g.i64" items)))

;; One documented `len` of `g.i64` at source line `line`.
(define (doc-render-len-module-at-line [line : i64]) : doc_render.DocModule
  (let
    [items : doc_item_vec.Vec (doc_item_vec.new)]
    (doc_item_vec.push-ref!
      (&mut items)
      (doc_extract.DocItem.Item
        (Function)
        "len"
        "Length."
        "(define (len [v : Vec]) : i64)"
        line))
    (doc-render-test-module "g.i64" items)))

;; Conflicting non-empty docs, signatures or source lines of one identity are
;; an error that names the module and the item; an empty graph stays empty.
(define (doc-render-consolidate-conflict-ok?) : bool
  (let
    [signatures : doc_module_vec.Vec (doc_module_vec.new)]
    [docs : doc_module_vec.Vec (doc_module_vec.new)]
    [lines : doc_module_vec.Vec (doc_module_vec.new)]
    [empty : doc_module_vec.Vec (doc_module_vec.new)]
    (doc_module_vec.push-ref!
      (&mut signatures)
      (doc-render-len-module "Length." "i64"))
    (doc_module_vec.push-ref!
      (&mut signatures)
      (doc-render-len-module "" "u64"))
    (doc_module_vec.push-ref!
      (&mut docs)
      (doc-render-len-module "Length." "i64"))
    (doc_module_vec.push-ref! (&mut docs) (doc-render-len-module "Size." "i64"))
    (doc_module_vec.push-ref! (&mut lines) (doc-render-len-module-at-line 3))
    (doc_module_vec.push-ref! (&mut lines) (doc-render-len-module-at-line 5))
    (and
      (match (doc_render.doc-module-list-consolidate (& signatures))
        [(Ok _) false]
        [(Err message)
          (string.eq
            message
            "doc: module `g.i64` has conflicting signatures for define-function `len`\n")])
      (match (doc_render.doc-module-list-consolidate (& docs))
        [(Ok _) false]
        [(Err message)
          (string.eq
            message
            "doc: module `g.i64` has conflicting docs for define-function `len`\n")])
      (match (doc_render.doc-module-list-consolidate (& lines))
        [(Ok _) false]
        [(Err message)
          (string.eq
            message
            "doc: module `g.i64` has conflicting source lines for define-function `len`\n")])
      (match (doc_render.doc-module-list-consolidate (& empty))
        [(Ok merged) (= (doc_module_vec.len (& merged)) 0)]
        [(Err _) false]))))

;; Many overlapping contributions keep every unique item past the initial
;; identity-map capacity.
(define (doc-render-consolidate-growth-ok?) : bool
  (let
    [first : doc_item_vec.Vec (doc_item_vec.new)]
    [second : doc_item_vec.Vec (doc_item_vec.new)]
    [modules : doc_module_vec.Vec (doc_module_vec.new)]
    (for [i (iterator.range 0 200)]
      (doc_item_vec.push-ref!
        (&mut first)
        (doc-render-test-item (Function) (& (string.int->string i)) "" "s")))
    (for [i (iterator.range 100 300)]
      (doc_item_vec.push-ref!
        (&mut second)
        (doc-render-test-item (Function) (& (string.int->string i)) "" "s")))
    (doc_module_vec.push-ref! (&mut modules) (doc-render-test-module "g" first))
    (doc_module_vec.push-ref!
      (&mut modules)
      (doc-render-test-module "g" second))
    (match (doc_render.doc-module-list-consolidate (& modules))
      [(Ok merged)
        (and
          (= (doc_module_vec.len (& merged)) 1)
          (match (doc_render.doc-module-docs
            (doc_render.doc-module-list-ref (& merged) 0))
            [(Extraction _ items)
              (and
                (= (doc_item_vec.len (& items)) 300)
                (string.eq
                  (doc_extract.doc-item-name
                    (doc_extract.doc-item-list-ref (& items) 299))
                  "299"))]))]
      [(Err _) false])))

(define (doc-render-smoke) : i64
  (let
    [rendered : String
      (doc_render.doc-render-markdown
        (doc_extract.doc-extract-source
          ";# Module docs with `code`, [links], <tag>, & amp.

;; ignored ordinary comment
;: Global docs for answer.
(define answer : i64 42)

;: Function docs with `tick` and [arg].
(define (add-one [x : i64]) : i64 (+ x 1))

;: Extern docs for host-log.
(extern (host-log [arg0 : String]) : unit)

;: Enum docs mention variants.
(defenum MaybeNumber
  (No)
  (Some i64))

;: Struct docs mention fields.
(defstruct Point
  (x i64)
  (y i64))"))]
    [empty-rendered : String
      (doc_render.doc-render-markdown
        (doc_extract.doc-extract-source "(define hidden : i64 1)\n"))]
    (cond
      [(not (string.eq rendered (doc-render-smoke-expected)))
        (io.panic "doc-render: markdown smoke mismatch")]
      [(not (string.eq empty-rendered (doc-render-empty-expected)))
        (io.panic "doc-render: empty markdown smoke mismatch")]
      [(not (doc-render-anchor-table-ok?))
        (io.panic "doc-render: anchor encoding table mismatch")]
      [(not (doc-render-distinct-names-ok?))
        (io.panic "doc-render: escape-looking names share an anchor")]
      [(not (doc-render-consolidate-ok?))
        (io.panic "doc-render: generated module contributions did not merge")]
      [(not (doc-render-consolidate-conflict-ok?))
        (io.panic "doc-render: conflicting identities were not rejected")]
      [(not (doc-render-consolidate-growth-ok?))
        (io.panic "doc-render: consolidation lost items past map growth")]
      [else 42])))