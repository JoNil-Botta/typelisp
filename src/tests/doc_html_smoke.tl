;; doc_html_smoke.tl - Runnable golden smoke for doc_html.tl.
(import stdlib.vector)
(import stdlib.io)
(import doc_html)
(import doc_render)
(import doc_extract)
(import (vector.vector doc_render.DocModule core) as doc_module_vec)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.string)

(define (doc-html-smoke-modules
  [docs : doc_extract.DocExtraction]
  [second-docs : doc_extract.DocExtraction]) : doc_module_vec.Vec
  (let
    [modules : doc_module_vec.Vec (doc_module_vec.with-capacity 2)]
    (doc_module_vec.push-ref!
      (&mut modules)
      (doc_render.DocModule.Module "smoke<&>.tl" docs))
    (doc_module_vec.push-ref!
      (&mut modules)
      (doc_render.DocModule.Module "second.tl" second-docs))
    modules))

;; The first smoke module's documentation, extracted afresh for each consumer.
(define (doc-html-smoke-docs) : doc_extract.DocExtraction
  (doc_extract.doc-extract-source
    ";# Module docs with `code`, [links], <tag>, & amp.
;# Quote docs say \"hello\".

;; ignored ordinary comment
;: Global docs for answer mention <answer>, & value, and \"quote\".
(define answer : i64 42)

;: Function docs with `tick` and [arg].
(define (add-one [x : i64]) : i64 (+ x 1))"))

(define (doc-html-opacity-smoke-ok?) : bool
  (let
    [source : String
      ";: Opaque storage.
(defstruct Whole (:repr c) (:opaque) (private-word i64))
;: Opaque state.
(defenum State (:opaque) (PrivateVariant i64))
;: Mixed storage.
(defstruct Mixed (public-word i64) (private-tag (Ptr i64) (:opaque)))
;: Mixed record with a field comment.
(defstruct Commented
  (public-slot i64)
  (private-slot i64 (:opaque)) ; private detail
  (internal-slot i64 (:opaque))
  (final-slot i64))"]
    [docs : doc_extract.DocExtraction
      (doc_extract.doc-extract-source (string.copy (& source)))]
    [page : String (doc_html.doc-html-render-module-page "vault.tl" docs)]
    [public-doc : String
      (doc_render.doc-render-markdown
        (doc_extract.doc-extract-source (string.copy (& source))))]
    [search : String
      (doc_html.doc-html-search-records-for-module
        "vault.html"
        (Module "vault.tl" (doc_extract.doc-extract-source source)))]
    (and
      (string.contains page "private-word")
      (string.contains page "PrivateVariant")
      (string.contains page "private-tag")
      (string.contains page "private detail")
      (string.contains public-doc "(defstruct Whole (:opaque))")
      (string.contains public-doc "(defenum State (:opaque))")
      (string.contains public-doc "(defstruct Mixed (public-word i64))")
      (not (string.contains public-doc "private-word"))
      (not (string.contains public-doc "PrivateVariant"))
      (not (string.contains public-doc "private-tag"))
      (not (string.contains public-doc "private detail"))
      (string.contains public-doc "(final-slot i64)")
      (string.contains search "\"signature\":\"(defstruct Mixed)\"")
      (string.contains search "\"signature\":\"(defenum State)\"")
      (not (string.contains search "private-word"))
      (not (string.contains search "PrivateVariant"))
      (not (string.contains search "private-tag"))
      (not (string.contains search "private detail")))))

(define (doc-html-exact-search-hit?
  [page : (& str)]
  [search : (& str)]
  [anchor : (& str)]
  [line : i64]) : bool
  (and
    (string.contains page (string.concat3-borrowed "id=\"" anchor "\""))
    (string.contains
      search
      (str_cat.str-cat
        "\"href\":\"types.html#"
        (string.copy anchor)
        "\",\"signature\":\"\",\"docs\":\"\",\"sourceLine\":"
        (string.int->string line)
        "}"))))

(define (doc-html-member-and-alias-smoke?) : bool
  (let
    [source : String
      ";: First type.
(defstruct A (:repr c)
  (value i64)
  (secret (Ptr i64) (:opaque))
  (ready? (Tuple i64 i64))
  (ready-63 bool))
;: Second type.
(defstruct B (value i64))
;: First result.
(defenum C
  (Ok (Tuple i64 i64)))
;: Second result.
(defenum D (Ok))
;: Hidden result.
(defenum Hidden (:opaque) (Invisible))
(import stdlib.string as strings)
;: Written alias.
(import stdlib.string as strings)
;: Distinct alias.
(import stdlib.io as files)
;: Duplicate alias note.
(import stdlib.string as strings)
(import stdlib.io as internal)
;: Macro import is separate.
(import (vector.vector i64) as generated)
;: Value with the alias's name.
(define strings : i64 42)
;: Qualified fields.
(defstruct T (pkg:alpha i64) (pkg:beta i64 (:opaque)))"]
    [page : String
      (doc_html.doc-html-module-section-with-source-url
        (doc_render.DocModule.Module
          "types.tl"
          (doc_extract.doc-extract-source (string.copy (& source))))
        "https://example.test/types.tl")]
    [search : String
      (doc_html.doc-html-search-records-for-module
        "types.html"
        (doc_render.DocModule.Module
          "types.tl"
          (doc_extract.doc-extract-source (string.copy (& source)))))]
    [second-page : String
      (doc_html.doc-html-module-section-with-source-url
        (doc_render.DocModule.Module
          "other.tl"
          (doc_extract.doc-extract-source (string.copy (& source))))
        "")]
    [second : String
      (doc_html.doc-html-search-records-for-module
        "types.html"
        (doc_render.DocModule.Module
          "other.tl"
          (doc_extract.doc-extract-source (string.copy (& source)))))]
    [markdown : String
      (doc_render.doc-render-markdown (doc_extract.doc-extract-source source))]
    (and
      (doc-html-exact-search-hit?
        page
        search
        "tl-types_2etl.struct-field.A.value"
        3)
      (doc-html-exact-search-hit?
        page
        search
        "tl-types_2etl.struct-field.B.value"
        8)
      (doc-html-exact-search-hit?
        page
        search
        "tl-types_2etl.struct-field.A.ready_3f"
        5)
      (doc-html-exact-search-hit?
        page
        search
        "tl-types_2etl.struct-field.A.ready-63"
        6)
      (doc-html-exact-search-hit?
        page
        search
        "tl-types_2etl.enum-variant.C.Ok"
        11)
      (doc-html-exact-search-hit?
        page
        search
        "tl-types_2etl.enum-variant.D.Ok"
        13)
      (doc-html-exact-search-hit?
        page
        search
        "tl-types_2etl.struct-field.T.pkg_3aalpha"
        29)
      (string.contains search "\"label\":\"T.pkg:alpha\"")
      (string.contains markdown "(defstruct T (pkg:alpha i64))")
      (not (string.contains markdown "pkg:beta"))
      (not (string.contains search "T.pkg:beta"))
      (not (string.contains search "struct-field.T.pkg_3abeta"))
      (not (string.contains search "struct-field.T.pkg\""))
      (not
        (string.contains page "id=\"tl-types_2etl.struct-field.T.pkg_3abeta\""))
      (not (string.contains page "id=\"tl-types_2etl.struct-field.T.pkg\""))
      (string.contains page "id=\"tl-types_2etl.defstruct.A\"")
      (string.contains page "href=\"https://example.test/types.tl#L3\"")
      (string.contains page "id=\"tl-types_2etl.import-alias.strings\"")
      (string.contains markdown "id=\"tl-.import-alias.strings\"")
      (string.contains markdown "id=\"tl-strings\"")
      (string.contains
        search
        "\"href\":\"types.html#tl-types_2etl.import-alias.strings\"")
      (string.contains
        search
        "\"signature\":\"(import stdlib.string as strings)\",\"docs\":\"Written alias.\",\"sourceLine\":18")
      (string.contains page "id=\"tl-types_2etl.import-alias.files\"")
      (string.contains
        search
        "\"signature\":\"(import stdlib.io as files)\",\"docs\":\"Distinct alias.\",\"sourceLine\":20")
      (doc-html-exact-search-hit?
        second-page
        second
        "tl-other_2etl.struct-field.A.value"
        3)
      (not (string.contains search "struct-field.A.secret"))
      (not (string.contains search "enum-variant.Hidden.Invisible"))
      (not (string.contains page "id=\"tl-types_2etl.struct-field.A.secret\""))
      (not
        (string.contains
          page
          "id=\"tl-types_2etl.enum-variant.Hidden.Invisible\""))
      (not (string.contains search "import-alias.internal"))
      (not (string.contains search "import-alias.generated"))
      (not (string.contains search "Duplicate alias note.")))))

(define (doc-html-smoke) : i64
  (let
    [docs : doc_extract.DocExtraction (doc-html-smoke-docs)]
    [second-docs : doc_extract.DocExtraction
      (doc_extract.doc-extract-source
        ";# Second module docs.

(define hidden : i64 1)")]
    [page : String
      (doc_html.doc-html-render-module-page "smoke<&>.tl" (doc-html-smoke-docs))]
    [graph : String
      (doc_html.doc-html-render-module-graph
        (doc-html-smoke-modules (doc-html-smoke-docs) second-docs))]
    [search-records : String
      (doc_html.doc-html-search-records-for-module
        "smoke.html"
        (Module "smoke<&>.tl" docs))]
    (if (and
      (doc-html-opacity-smoke-ok?)
      (doc_html.doc-html-require-contains
        page
        "<!doctype html>"
        "doc-html: doctype missing")
      (doc_html.doc-html-require-contains
        page
        "<title>TypeLisp API: smoke&lt;&amp;&gt;.tl</title>"
        "doc-html: title escaping missing")
      (doc_html.doc-html-require-contains
        page
        "id=\"tl-smoke_3c_26_3e_2etl\""
        "doc-html: module anchor missing")
      (doc_html.doc-html-require-contains
        page
        "Module docs with `code`, [links], &lt;tag&gt;, &amp; amp.<br>"
        "doc-html: module doc escaping missing")
      (doc_html.doc-html-require-contains
        page
        "Quote docs say &quot;hello&quot;."
        "doc-html: quote escaping missing")
      (doc_html.doc-html-require-contains
        page
        "id=\"tl-smoke_3c_26_3e_2etl.define.answer\""
        "doc-html: item anchor missing")
      (doc_html.doc-html-require-contains
        page
        "<code class=\"language-typelisp\">(<span class=\"tl-syn-keyword\">define</span> <span class=\"tl-syn-definition\">answer</span> : <span class=\"tl-syn-type\">i64</span> <span class=\"tl-syn-number\">42</span>)</code>"
        "doc-html: signature code block missing")
      (doc_html.doc-html-require-contains
        page
        "Global docs for answer mention &lt;answer&gt;, &amp; value, and &quot;quote&quot;."
        "doc-html: item doc escaping missing")
      (doc_html.doc-html-require-contains
        page
        "href=\"#tl-smoke_3c_26_3e_2etl.define-function.add-one\""
        "doc-html: item nav link missing")
      (doc_html.doc-html-require-contains
        graph
        "<nav class=\"tl-doc-module-nav\" aria-label=\"Modules\">"
        "doc-html: module nav missing")
      (doc_html.doc-html-require-contains
        graph
        "href=\"#tl-second_2etl\""
        "doc-html: second module nav link missing")
      (doc_html.doc-html-require-contains
        graph
        "Second module docs."
        "doc-html: second module docs missing")
      (doc_html.doc-html-require-contains
        graph
        "No documented declarations."
        "doc-html: empty item message missing")
      (doc_html.doc-html-require-contains
        search-records
        "\"href\":\"smoke.html#tl-smoke_3c_26_3e_2etl.define.answer\",\"signature\":\"(define answer : i64)\""
        "doc-html: global search href or signature missing")
      (doc_html.doc-html-require-contains
        search-records
        "\"sourceLine\":6"
        "doc-html: declaration search source line missing")
      (doc_html.doc-html-require-contains
        search-records
        "Global docs for answer mention \\u003canswer\\u003e, \\u0026 value"
        "doc-html: declaration search docs escaping missing")
      (doc_html.doc-html-require-contains
        search-records
        "{\"identity\":\"tl-smoke_3c_26_3e_2etl.define-function.add-one\",\"kind\":\"define-function\",\"label\":\"add-one\",\"module\":\"smoke\\u003c\\u0026\\u003e.tl\",\"href\":\"smoke.html#tl-smoke_3c_26_3e_2etl.define-function.add-one\",\"signature\":\"(define (add-one [x : i64]) : i64)\",\"docs\":\"Function docs with `tick` and [arg].\",\"sourceLine\":9}"
        "doc-html: function search record differs"))
      42
      0)))

(test
  doc-html-search-signatures
  (let
    [docs : doc_extract.DocExtraction
      (doc_extract.doc-extract-source
        ";: Typed function.
(define (pair [values : (Array i64 2)]) (:cold)
  : (Tuple i64 i64)
  (tuple (array-ref values 0) (array-ref values 1)))
;: Implicit return type.
(define (ping)
  (print \"ping\"))
;: Macro with a body.
(defmacro (wrap [value : Expr]) : Expr
  (quote (begin (unquote value))))
")]
    [search : String
      (doc_html.doc-html-search-records-for-module
        "test.html"
        (Module "test.tl" docs))]
    (unless
      (and
        (string.contains
          search
          "\"signature\":\"(define (pair [values : (Array i64 2)]) (:cold)\\n  : (Tuple i64 i64))\"")
        (string.contains search "\"signature\":\"(define (ping))\"")
        (string.contains
          search
          "\"signature\":\"(defmacro (wrap [value : Expr]) : Expr)\""))
      (io.panic
        "doc-html: search signatures must stop after the declaration header"))))

(define (doc-html-syntax-smoke) : bool
  (let
    [html : String
      (doc_html.doc-html-code-block
        (str_cat.str-cat
          ";# docs <tag> &\n"
          "; ordinary comment\n"
          "(define (add-one [x : i64]) : i64\n"
          "  (let [flag : bool true]\n"
          "        [ch : char '\\n']\n"
          "        [plain-ch : char 'a']\n"
          "        [text : String \"a\\n<>&\"]\n"
          "        [hex : u64 0x2a]\n"
          "        [bin : i64 0b1010]\n"
          "        [flt : f64 -1.25e+3]\n"
          "        [n : i64 -42]\n"
          "        [ptr : (Ptr Point) (ptr-null)]\n"
          "    (when false (return (+ n 1)))\n"
          "    (if (not flag) (deref (box n)) (custom-call Point text))
"
          "    (unsafe (ptr-read (& ptr)))))\n"
          "(defstruct Point (x i64))\n"
          "(defenum Shape (Circle i64))\n"))]
    [tl-html : String
      (doc_html.doc-html-code-block-with-info "tl" "" "(if true 1 0)\n")]
    [plain-html : String
      (doc_html.doc-html-code-block-with-info
        "text"
        "m<>&"
        "(define x : i64 1)\n")]
    (and
      (doc_html.doc-html-require-contains
        html
        "<span class=\"tl-syn-doc-comment\">;# docs &lt;tag&gt; &amp;</span>"
        "doc-html: documentation comment highlighting missing")
      (doc_html.doc-html-require-contains
        html
        "<span class=\"tl-syn-comment\">; ordinary comment</span>"
        "doc-html: ordinary comment highlighting missing")
      (doc_html.doc-html-require-contains
        html
        "(<span class=\"tl-syn-keyword\">define</span> (<span class=\"tl-syn-definition\">add-one</span>"
        "doc-html: keyword or definition-name highlighting missing")
      (doc_html.doc-html-require-contains
        html
        "[<span class=\"tl-syn-binding\">x</span> : <span class=\"tl-syn-type\">i64</span>]"
        "doc-html: binding or primitive type highlighting missing")
      (doc_html.doc-html-require-contains
        html
        "<span class=\"tl-syn-boolean\">true</span>"
        "doc-html: boolean highlighting missing")
      (doc_html.doc-html-require-contains
        html
        "<span class=\"tl-syn-string\">'\\n'</span>"
        "doc-html: escaped char literal highlighting missing")
      (doc_html.doc-html-require-contains
        html
        "<span class=\"tl-syn-string\">'a'</span>"
        "doc-html: char literal highlighting missing")
      (doc_html.doc-html-require-contains
        html
        "<span class=\"tl-syn-string\">&quot;a<span class=\"tl-syn-escape\">\\n</span>&lt;&gt;&amp;&quot;</span>"
        "doc-html: string or escape highlighting missing")
      (doc_html.doc-html-require-contains
        html
        "<span class=\"tl-syn-number\">0x2a</span>"
        "doc-html: hex number highlighting missing")
      (doc_html.doc-html-require-contains
        html
        "<span class=\"tl-syn-number\">0b1010</span>"
        "doc-html: binary number highlighting missing")
      (doc_html.doc-html-require-contains
        html
        "<span class=\"tl-syn-number\">-1.25e+3</span>"
        "doc-html: float number highlighting missing")
      (doc_html.doc-html-require-contains
        html
        "<span class=\"tl-syn-number\">-42</span>"
        "doc-html: integer number highlighting missing")
      (doc_html.doc-html-require-contains
        html
        "(<span class=\"tl-syn-builtin\">ptr-null</span>)"
        "doc-html: builtin highlighting missing")
      (doc_html.doc-html-require-contains
        html
        "(<span class=\"tl-syn-operator\">+</span> n <span class=\"tl-syn-number\">1</span>)"
        "doc-html: arithmetic operator highlighting missing")
      (doc_html.doc-html-require-contains
        html
        "(<span class=\"tl-syn-operator\">&amp;</span> ptr)"
        "doc-html: reference operator highlighting missing")
      (doc_html.doc-html-require-contains
        html
        "(<span class=\"tl-syn-type\">Ptr</span> <span class=\"tl-syn-type\">Point</span>)"
        "doc-html: constructor or user type highlighting missing")
      (doc_html.doc-html-require-contains
        html
        "(<span class=\"tl-syn-call\">custom-call</span> <span class=\"tl-syn-type\">Point</span> text)"
        "doc-html: function-call highlighting missing")
      (doc_html.doc-html-require-contains
        html
        "(<span class=\"tl-syn-keyword\">defstruct</span> <span class=\"tl-syn-definition\">Point</span>"
        "doc-html: type definition highlighting missing")
      (doc_html.doc-html-require-contains
        tl-html
        "<code class=\"language-tl\">(<span class=\"tl-syn-keyword\">if</span> <span class=\"tl-syn-boolean\">true</span>"
        "doc-html: tl language alias highlighting missing")
      (doc_html.doc-html-require-contains
        plain-html
        "<pre><code class=\"language-text\" data-meta=\"m&lt;&gt;&amp;\">(define x : i64 1)\n</code></pre>\n"
        "doc-html: non-TypeLisp code fence behavior changed"))))

(define (main) : i64
  (if (and
    (= (doc-html-smoke) 42)
    (doc-html-syntax-smoke)
    (doc-html-member-and-alias-smoke?))
    42
    0))