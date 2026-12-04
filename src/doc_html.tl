;; doc_html.tl - Deterministic HTML renderer for extracted docs.
;;
;; The renderer stays in TypeLisp and consumes the same extracted documentation
;; model as the Markdown renderer. Anchors intentionally reuse `doc-render-anchor`
;; so standalone item links remain compatible with existing Markdown anchors.
(import stdlib.iterator)
(import stdlib.text_buf)
(import stdlib.io)
(import stdlib.vector)
(import doc_render)
(import doc_extract)
(import (vector.vector doc_extract.DocItem core) as doc_item_vec)
(import (vector.vector doc_render.DocModule core) as doc_module_vec)
(import stdlib.byte_buf_core as byte_buf)
(import stdlib.string)
(import source_text_core as source_text)
(import stdlib.str_cat_runtime as str_cat)

(define (doc-html-escape-one [text : (& text str)] [idx : i64])
  (:cold) : String
  (let
    [c : char (string.string-ref text idx)]
    (cond
      [(= c '&') "&amp;"]
      [(= c '<') "&lt;"]
      [(= c '>') "&gt;"]
      [(= c '"') "&quot;"]
      [else (string.substring text idx 1)])))

(define (doc-html-escape [text : (& text str)])
  (:cold) : String
  (let
    [n : i64 (string.string-length text)]
    [out : byte_buf.ByteBufBuilder (byte_buf.byte-buf-builder-with-capacity n)]
    (for [i (iterator.range 0 n)]
      (byte_buf.byte-buf-builder-append-string
        (&mut out)
        (doc-html-escape-one text i)))
    (byte_buf.byte-buf-builder-finish-string (& out))))

(define (doc-html-escape-text-one [text : (& text str)] [idx : i64])
  (:cold) : String
  (let
    [c : char (string.string-ref text idx)]
    (if (= c '\n')
      "<br>\n"
      (if (= c '\r')
        ""
        (doc-html-escape-one text idx)))))

(define (doc-html-escape-text [text : (& text str)])
  (:cold) : String
  (let
    [n : i64 (string.string-length text)]
    [out : byte_buf.ByteBufBuilder (byte_buf.byte-buf-builder-with-capacity n)]
    (for [i (iterator.range 0 n)]
      (byte_buf.byte-buf-builder-append-string
        (&mut out)
        (doc-html-escape-text-one text i)))
    (byte_buf.byte-buf-builder-finish-string (& out))))

(define (doc-html-page-open [title : String])
  (:cold) : String
  (str_cat.str-cat
    "<!doctype html>\n<html lang=\"en\">\n<head>\n<meta charset=\"utf-8\">\n<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\n<title>"
    (doc-html-escape title)
    "</title>\n<link rel=\"stylesheet\" href=\"typelisp-docs.css\">\n</head>\n<body class=\"tl-docs\">\n"
    ""
    ""))

(define (doc-html-page-open-with-metadata
  [title : String]
  [compiler-identity : String]
  [source-identity : String]
  [package-identity : String])
  (:cold) : String
  (str_cat.str-cat
    "<!doctype html>\n<html lang=\"en\">\n<head>\n<meta charset=\"utf-8\">\n<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\n<title>"
    (doc-html-escape title)
    "</title>\n<meta name=\"typelisp-compiler-identity\" content=\""
    (doc-html-escape compiler-identity)
    "\">\n<meta name=\"typelisp-source-identity\" content=\""
    (doc-html-escape source-identity)
    "\">\n<meta name=\"typelisp-package-identity\" content=\""
    (doc-html-escape package-identity)
    "\">\n<link rel=\"stylesheet\" href=\"typelisp-docs.css\">\n<script defer src=\"typelisp-docs-search-index.js\"></script>\n<script defer src=\"typelisp-docs.js\"></script>\n</head>\n<body class=\"tl-docs\">\n"
    ""
    ""))

(define (doc-html-page-close)
  (:cold) : String
  "</body>\n</html>\n")

(define (doc-html-header [title : (& str)] [subtitle : (& str)])
  (:cold) : String
  (str_cat.str-cat
    "<header class=\"tl-doc-header\">\n<h1>"
    (doc-html-escape title)
    "</h1>\n<p><code>"
    (doc-html-escape subtitle)
    "</code></p>\n</header>\n"))

(define (doc-html-doc-block
  [class-name : String]
  [doc-text : (& str)]
  [empty-text : (& str)])
  (:cold) : String
  (if (= (string.string-length doc-text) 0)
    (str_cat.str-cat
      "<p class=\"tl-doc-empty\">"
      (doc-html-escape empty-text)
      "</p>\n")
    (str_cat.str-cat
      "<div class=\""
      class-name
      "\"><p>"
      (doc-html-escape-text doc-text)
      "</p></div>\n")))

(define (doc-html-code-block-meta-attr [meta : (& str)])
  (:cold) : String
  (if (= (string.string-length meta) 0)
    ""
    (str_cat.str-cat " data-meta=\"" (doc-html-escape meta) "\"")))

(define (doc-html-syntax-span [class-name : String] [text : String])
  (:cold) : String
  (str_cat.str-cat
    "<span class=\""
    class-name
    "\">"
    (doc-html-escape text)
    "</span>"))

(define (doc-html-syntax-space? [c : char])
  (:cold) : bool
  (or (= c ' ') (= c '\t') (= c '\n') (= c '\r')))

(define (doc-html-syntax-alpha? [c : char])
  (:cold) : bool
  (or (and (>= c 'A') (<= c 'Z')) (and (>= c 'a') (<= c 'z'))))

(define (doc-html-syntax-upper? [c : char])
  (:cold) : bool
  (and (>= c 'A') (<= c 'Z')))

(define (doc-html-syntax-digit? [c : char])
  (:cold) : bool
  (and (>= c '0') (<= c '9')))

(define (doc-html-syntax-hex-digit? [c : char])
  (:cold) : bool
  (or
    (doc-html-syntax-digit? c)
    (and (>= c 'A') (<= c 'F'))
    (and (>= c 'a') (<= c 'f'))))

(define (doc-html-syntax-ident-start? [c : char])
  (:cold) : bool
  (or (doc-html-syntax-alpha? c) (= c '_')))

(define (doc-html-syntax-ident-part? [c : char])
  (:cold) : bool
  (or
    (doc-html-syntax-ident-start? c)
    (doc-html-syntax-digit? c)
    (= c '!')
    (= c '?')
    (= c '*')
    (= c '/')
    (= c '<')
    (= c '>')
    (= c '=')
    (= c '+')
    (= c '-')))

(define (doc-html-syntax-wordish? [c : char])
  (:cold) : bool
  (or (doc-html-syntax-alpha? c) (doc-html-syntax-digit? c) (= c '_') (= c '-')))

(define (doc-html-syntax-operator-start? [c : char])
  (:cold) : bool
  (or
    (= c '!')
    (= c '<')
    (= c '>')
    (= c '=')
    (= c '+')
    (= c '-')
    (= c '*')
    (= c '/')
    (= c '%')
    (= c '&')))

(define (doc-html-syntax-token-start? [c : char])
  (:cold) : bool
  (or (doc-html-syntax-ident-start? c) (doc-html-syntax-operator-start? c)))

(define (doc-html-syntax-token-delim? [c : char])
  (:cold) : bool
  (or
    (doc-html-syntax-space? c)
    (= c '(')
    (= c ')')
    (= c '[')
    (= c ']')
    (= c '"')
    (= c '\'')
    (= c ';')))

(define (doc-html-syntax-token-end [source : (& source str)] [start : i64])
  (:cold) : i64
  (let
    [i : i64 start]
    [n : i64 (string.string-length source)]
    [done : bool false]
    (while (and (not done) (< i n))
      (if (doc-html-syntax-token-delim? (string.string-ref source i))
        (set! done true)
        (+= i 1)))
    i))

(define (doc-html-syntax-number-start? [source : (& source str)] [start : i64])
  (:cold) : bool
  (let
    [n : i64 (string.string-length source)]
    (if (>= start n)
      false
      (let
        [c : char (string.string-ref source start)]
        [prev-ok : bool
          (if (= start 0)
            true
            (not
              (doc-html-syntax-wordish? (string.string-ref source (- start 1)))))]
        (and
          prev-ok
          (or
            (doc-html-syntax-digit? c)
            (and
              (= c '-')
              (< (+ start 1) n)
              (doc-html-syntax-digit? (string.string-ref source (+ start 1))))))))))

(define (doc-html-syntax-string-end [source : (& source str)] [start : i64])
  (:cold) : i64
  (let
    [i : i64 (+ start 1)]
    [n : i64 (string.string-length source)]
    [done : bool false]
    (while (and (< i n) (not done))
      (let
        [c : char (string.string-ref source i)]
        (if (= c '\\')
          (+= i 2)
          (if (= c '"')
            (begin
              (set! done true)
              (+= i 1))
            (+= i 1)))))
    i))

(define (doc-html-syntax-valid-escape-end
  [source : (& source str)]
  [start : i64]
  [limit : i64])
  (:cold) : i64
  (if (>= (+ start 1) limit)
    start
    (let
      [payload : char (string.string-ref source (+ start 1))]
      (cond
        [(or
            (= payload 'n')
            (= payload 't')
            (= payload 'r')
            (= payload '0')
            (= payload '\\')
            (= payload '"')
            (= payload '\''))
          (+ start 2)]
        [(= payload 'x')
          (if (and
            (< (+ start 3) limit)
            (doc-html-syntax-hex-digit? (string.string-ref source (+ start 2)))
            (doc-html-syntax-hex-digit? (string.string-ref source (+ start 3))))
            (+ start 4)
            start)]
        [else start]))))

(define (doc-html-syntax-render-string
  [source : (& source str)]
  [start : i64]
  [end : i64])
  (:cold) : String
  (let
    [i : i64 start]
    [out : byte_buf.ByteBufBuilder
      (byte_buf.byte-buf-builder-with-capacity (- end start))]
    (byte_buf.byte-buf-builder-append-string
      (&mut out)
      "<span class=\"tl-syn-string\">")
    (while (< i end)
      (if (= (string.string-ref source i) '\\')
        (let
          [escape-end : i64 (doc-html-syntax-valid-escape-end source i end)]
          (if (> escape-end i)
            (begin
              (byte_buf.byte-buf-builder-append-string
                (&mut out)
                "<span class=\"tl-syn-escape\">")
              (byte_buf.byte-buf-builder-append-string
                (&mut out)
                (doc-html-escape (string.substring source i (- escape-end i))))
              (byte_buf.byte-buf-builder-append-string (&mut out) "</span>")
              (set! i escape-end))
            (begin
              (byte_buf.byte-buf-builder-append-string
                (&mut out)
                (doc-html-escape-one source i))
              (+= i 1))))
        (begin
          (byte_buf.byte-buf-builder-append-string
            (&mut out)
            (doc-html-escape-one source i))
          (+= i 1))))
    (byte_buf.byte-buf-builder-append-string (&mut out) "</span>")
    (byte_buf.byte-buf-builder-finish-string (& out))))

(define (doc-html-syntax-char-escape? [c : char])
  (:cold) : bool
  (or (= c 'n') (= c 't') (= c 'r') (= c '0') (= c '\\') (= c '\'')))

(define (doc-html-syntax-char-literal-end
  [source : (& source str)]
  [start : i64])
  (:cold) : i64
  (let
    [n : i64 (string.string-length source)]
    (if (< (+ start 1) n)
      (let
        [payload : char (string.string-ref source (+ start 1))]
        (cond
          [(= payload '\\')
            (if (and
              (< (+ start 3) n)
              (doc-html-syntax-char-escape?
                (string.string-ref source (+ start 2)))
              (= (string.string-ref source (+ start 3)) '\''))
              (+ start 4)
              start)]
          [(or (= payload '\'') (= payload '\n') (= payload '\r')) start]
          [else
            (if (and
              (< (+ start 2) n)
              (= (string.string-ref source (+ start 2)) '\''))
              (+ start 3)
              start)]))
      start)))

(define (doc-html-syntax-list-member? [items : (& str)] [token : (& str)])
  (:cold) : bool
  (let
    [needle : String (string.concat3-borrowed "|" token "|")]
    (string.contains items needle)))

(define (doc-html-syntax-keyword? [token : (& str)])
  (:cold) : bool
  (doc-html-syntax-list-member?
    "|comptime|defdispatch|defstruct|defmacro|defenum|define|include-str|include-bin|spmd-shuffle|spmd-broadcast|spmd-reduce|with-arena|with-escape|with|unquote-splicing|unquote|quasiquote|quote|foreach|unsafe|return|export|extern|import|module|lambda|begin|while|match|unless|when|cond|cast|test|try|set!|type|init|ann|let|and|or|if|"
    token))

(define (doc-html-syntax-builtin? [token : (& str)])
  (:cold) : bool
  (doc-html-syntax-list-member?
    "|ptr-addr-of|ptr-offset|ptr-write!|ptr-null?|ptr-null|ptr-read|ptr-cast|ptr->int|int->ptr|array-ref|tuple-ref|deref|string-from-bytes|string-data|program-argc|program-argv|program-envp|cpuid-eax|cpuid-ebx|cpuid-ecx|cpuid-edx|xgetbv|syscall|box|array|tuple|"
    token))

(define (doc-html-syntax-operator? [token : (& str)])
  (:cold) : bool
  (doc-html-syntax-list-member?
    "|->|!=|<=|>=|+|-|*|/|%|=|<|>|bit-and|bit-or|bit-xor|bit-not|shl|shr|not|neg|&mut|&|"
    token))

(define (doc-html-syntax-boolean? [token : (& token str)])
  (:cold) : bool
  (or (string.eq token "true") (string.eq token "false")))

(define (doc-html-syntax-type? [token : (& str)])
  (:cold) : bool
  (doc-html-syntax-list-member?
    "|i64|i32|i16|i8|u64|u32|u16|u8|f64|f32|bool|char|String|str|unit|never|Array|Tuple|CFunc|Box|MutPtr|Ptr|"
    token))

(define (doc-html-syntax-head-position? [source : (& source str)] [start : i64])
  (:cold) : bool
  (and (> start 0) (= (string.string-ref source (- start 1)) '(')))

(define (doc-html-syntax-skip-back-spaces [source : (& source str)] [pos : i64])
  (:cold) : i64
  (let
    [i : i64 pos]
    [done : bool false]
    (while (and (not done) (>= i 0))
      (if (doc-html-syntax-space? (string.string-ref source i))
        (-= i 1)
        (set! done true)))
    i))

(define (doc-html-syntax-word-start-back [source : (& source str)] [pos : i64])
  (:cold) : i64
  (let
    [i : i64 pos]
    [done : bool false]
    (while (and (not done) (>= i 0))
      (if (doc-html-syntax-ident-part? (string.string-ref source i))
        (-= i 1)
        (set! done true)))
    (+ i 1)))

(define (doc-html-syntax-preceding-form [source : (& source str)] [start : i64])
  (:cold) : String
  (let
    [before : i64 (doc-html-syntax-skip-back-spaces source (- start 1))]
    (if (and (>= before 0) (= (string.string-ref source before) '('))
      (set! before (doc-html-syntax-skip-back-spaces source (- before 1)))
      unit)
    (if (< before 0)
      ""
      (let
        [word-start : i64 (doc-html-syntax-word-start-back source before)]
        (if (and
          (> word-start 0)
          (= (string.string-ref source (- word-start 1)) '('))
          (string.substring source word-start (+ (- before word-start) 1))
          "")))))

(define (doc-html-syntax-definition-name?
  [source : (& source str)]
  [start : i64])
  (:cold) : bool
  (let
    [form : String (doc-html-syntax-preceding-form source start)]
    (or
      (string.eq form "define")
      (string.eq form "defmacro")
      (string.eq form "defdispatch")
      (string.eq form "defstruct")
      (string.eq form "defenum"))))

(define (doc-html-syntax-token-class
  [source : (& source str)]
  [start : i64]
  [token : (& str)])
  (:cold) : String
  (let
    [head : bool (doc-html-syntax-head-position? source start)]
    [before : i64 (doc-html-syntax-skip-back-spaces source (- start 1))]
    (cond
      [(and head (doc-html-syntax-keyword? token)) "tl-syn-keyword"]
      [(and head (doc-html-syntax-builtin? token)) "tl-syn-builtin"]
      [(and head (doc-html-syntax-operator? token)) "tl-syn-operator"]
      [(doc-html-syntax-definition-name? source start) "tl-syn-definition"]
      [(and (>= before 0) (= (string.string-ref source before) '['))
        "tl-syn-binding"]
      [(doc-html-syntax-boolean? token) "tl-syn-boolean"]
      [(doc-html-syntax-type? token) "tl-syn-type"]
      [(doc-html-syntax-upper? (string.string-ref token 0)) "tl-syn-type"]
      [(and head (doc-html-syntax-ident-start? (string.string-ref token 0)))
        "tl-syn-call"]
      [else ""])))

(define (doc-html-syntax-language? [language : (& str)])
  (:cold) : bool
  (or (string.eq language "typelisp") (string.eq language "tl")))

(define (doc-html-highlight-typelisp [source : (& source str)])
  (:cold) : String
  (let
    [i : i64 0]
    [n : i64 (string.string-length source)]
    [out : byte_buf.ByteBufBuilder (byte_buf.byte-buf-builder-with-capacity n)]
    (while (< i n)
      (let
        [c : char (string.string-ref source i)]
        (cond
          [(= c ';')
            (let
              [end : i64 (source_text.line-end source i)]
              [line : String (string.substring source i (- end i))]
              [class-name : String
                (if (and
                  (< (+ i 1) n)
                  (or
                    (= (string.string-ref source (+ i 1)) '#')
                    (= (string.string-ref source (+ i 1)) ':')))
                  "tl-syn-doc-comment"
                  "tl-syn-comment")]
              (byte_buf.byte-buf-builder-append-string
                (&mut out)
                (doc-html-syntax-span class-name line))
              (set! i end))]
          [(= c '"')
            (let
              [end : i64 (doc-html-syntax-string-end source i)]
              (byte_buf.byte-buf-builder-append-string
                (&mut out)
                (doc-html-syntax-render-string source i end))
              (set! i end))]
          [(= c '\'')
            (let
              [end : i64 (doc-html-syntax-char-literal-end source i)]
              (if (> end i)
                (begin
                  (byte_buf.byte-buf-builder-append-string
                    (&mut out)
                    (doc-html-syntax-span
                      "tl-syn-string"
                      (string.substring source i (- end i))))
                  (set! i end))
                (begin
                  (byte_buf.byte-buf-builder-append-string
                    (&mut out)
                    (doc-html-escape-one source i))
                  (+= i 1))))]
          [(doc-html-syntax-number-start? source i)
            (let
              [end : i64 (doc-html-syntax-token-end source i)]
              (byte_buf.byte-buf-builder-append-string
                (&mut out)
                (doc-html-syntax-span
                  "tl-syn-number"
                  (string.substring source i (- end i))))
              (set! i end))]
          [(doc-html-syntax-token-start? c)
            (let
              [end : i64 (doc-html-syntax-token-end source i)]
              [token : String (string.substring source i (- end i))]
              [class-name : String (doc-html-syntax-token-class source i token)]
              (byte_buf.byte-buf-builder-append-string
                (&mut out)
                (if (= (string.string-length class-name) 0)
                  (doc-html-escape token)
                  (doc-html-syntax-span class-name token)))
              (set! i end))]
          [else
            (byte_buf.byte-buf-builder-append-string
              (&mut out)
              (doc-html-escape-one source i))
            (+= i 1)])))
    (byte_buf.byte-buf-builder-finish-string (& out))))

(define (doc-html-code-block-with-info
  [language : (& str)]
  [meta : (& str)]
  [source : (& str)])
  (:cold) : String
  (str_cat.str-cat
    "<pre><code class=\"language-"
    (doc-html-escape language)
    "\""
    (doc-html-code-block-meta-attr meta)
    ">"
    (if (doc-html-syntax-language? language)
      (doc-html-highlight-typelisp source)
      (doc-html-escape source))
    "</code></pre>\n"))

(define (doc-html-code-block [source : (& str)])
  (:cold) : String
  (doc-html-code-block-with-info "typelisp" "" source))

(define (doc-html-item-nav
  [path : (& str)]
  [items : (& items doc_item_vec.Vec)])
  (:cold) : String
  (if (= (doc_item_vec.len items) 0)
    ""
    (let
      [out : text_buf.TextBuf (text_buf.empty)]
      (text_buf.append!
        out
        "<nav class=\"tl-doc-item-nav\" aria-label=\"Declarations\">\n<h3>Declarations</h3>\n<ul>\n")
      (for [item (doc_item_vec.view items)]
        (match item
          [(Item _ name _ _ _)
            (text_buf.append!
              out
              (str_cat.str-cat
                "<li><a href=\"#"
                (doc_render.doc-render-item-anchor path item)
                "\"><code>"
                (doc-html-escape name)
                "</code></a></li>\n"))]))
      (text_buf.append! out "</ul>\n</nav>\n")
      (text_buf.render out))))

(define (doc-html-source-anchor [source-url : (& str)] [line : i64])
  (:cold) : String
  (if (= (string.string-length source-url) 0)
    ""
    (str_cat.str-cat
      "<a class=\"tl-doc-source-link\" href=\""
      (doc-html-escape source-url)
      (if (> line 0)
        (str_cat.str-cat "#L" (string.int->string line) "")
        "")
      "\">view source"
      (if (> line 0)
        (str_cat.str-cat " (line " (string.int->string line) ")")
        "")
      "</a>")))

(define (doc-html-source-link [source-url : (& str)] [line : i64])
  (:cold) : String
  (if (= (string.string-length source-url) 0)
    ""
    (str_cat.str-cat
      "<dt>Source</dt><dd>"
      (doc-html-source-anchor source-url line)
      "</dd>")))

(define (doc-html-members
  [path : (& str)]
  [source-url : (& str)]
  [item : (& item doc_extract.DocItem)])
  (:cold) : String
  (let
    [members : (__tl_dyn-array doc_extract.DocPublicMember)
      (doc_extract.doc-item-public-members item)]
    (when (= (array-length members) 0) (return ""))
    (match item
      [(Item parent-kind owner _ _ _)
        (let
          [kind : String (doc_render.doc-render-member-kind parent-kind)]
          [out : text_buf.TextBuf (text_buf.empty)]
          (text_buf.append! out "<ul class=\"tl-doc-members\">\n")
          (for [member (& members)]
            (text_buf.append!
              out
              (str_cat.str-cat
                "<li id=\""
                (doc_render.doc-render-member-anchor
                  path
                  (& kind)
                  owner
                  (& member.name))
                "\"><code>"
                (doc-html-escape (& member.name))
                "</code> "
                (doc-html-source-anchor source-url member.source-line)
                "</li>\n")))
          (text_buf.append! out "</ul>\n")
          (text_buf.render out))])))

(define (doc-html-item
  [path : (& str)]
  [source-url : (& str)]
  [item : (& doc_extract.DocItem)]
  [show-representation? : bool])
  (:cold) : String
  (match item
    [(Item kind name doc-text signature line)
      (let
        [anchor : String (doc_render.doc-render-item-anchor path item)]
        (str_cat.str-cat
          "<a id=\""
          (string.copy (& anchor))
          "\"></a>\n<section class=\"tl-doc-item\" data-doc-identity=\""
          (string.copy (& anchor))
          "\">\n<h3><a href=\"#"
          anchor
          "\">"
          (doc-html-escape name)
          "</a></h3>\n<dl class=\"tl-doc-meta\"><dt>Kind</dt><dd>"
          (doc-html-escape (& (doc_extract.doc-kind-name kind)))
          "</dd>"
          (doc-html-source-link source-url line)
          "</dl>\n"
          (if show-representation?
            (doc-html-code-block signature)
            (doc-html-code-block
              (& (doc_extract.doc-item-public-signature item))))
          (doc-html-members path source-url item)
          (doc-html-doc-block "tl-doc-item-text" doc-text "No item docs.")
          "</section>\n"))]))

(define (doc-html-items
  [path : (& str)]
  [source-url : (& str)]
  [items : (& items doc_item_vec.Vec)]
  [show-representation? : bool])
  (:cold) : String
  (if (= (doc_item_vec.len items) 0)
    "<p class=\"tl-doc-empty\">No documented declarations.</p>\n"
    (let
      [out : text_buf.TextBuf (text_buf.empty)]
      (for [item (doc_item_vec.view items)]
        (text_buf.append!
          out
          (doc-html-item path source-url item show-representation?)))
      (text_buf.render out))))

(define (doc-html-json-escape-one [text : (& text str)] [idx : i64])
  (:cold) : String
  (let
    [c : char (string.string-ref text idx)]
    (cond
      [(= c '"') "\\\""]
      [(= c '\\') "\\\\"]
      [(= c '\n') "\\n"]
      [(= c '\r') "\\r"]
      [(= c '\t') "\\t"]
      ;; Avoid closing an inline script if a future consumer embeds the same
      ;; deterministic JSON payload instead of loading it as an asset.
      [(= c '<') "\\u003c"]
      [(= c '>') "\\u003e"]
      [(= c '&') "\\u0026"]
      [else (string.substring text idx 1)])))

(define (doc-html-json-string [text : (& text str)])
  (:cold) : String
  (let
    [n : i64 (string.string-length text)]
    [out : byte_buf.ByteBufBuilder
      (byte_buf.byte-buf-builder-with-capacity (+ n 2))]
    (byte_buf.byte-buf-builder-append-string (&mut out) "\"")
    (for [i (iterator.range 0 n)]
      (byte_buf.byte-buf-builder-append-string
        (&mut out)
        (doc-html-json-escape-one text i)))
    (byte_buf.byte-buf-builder-append-string (&mut out) "\"")
    (byte_buf.byte-buf-builder-finish-string (& out))))

(define (doc-html-search-record
  [identity : (& str)]
  [kind : (& str)]
  [label : (& str)]
  [module-path : (& str)]
  [href : (& str)]
  [signature : (& str)]
  [doc-text : (& str)]
  [source-line : i64])
  (:cold) : String
  (str_cat.str-cat
    "{\"identity\":"
    (doc-html-json-string identity)
    ",\"kind\":"
    (doc-html-json-string kind)
    ",\"label\":"
    (doc-html-json-string label)
    ",\"module\":"
    (doc-html-json-string module-path)
    ",\"href\":"
    (doc-html-json-string href)
    ",\"signature\":"
    (doc-html-json-string signature)
    ",\"docs\":"
    (doc-html-json-string
      (string.substring-view
        doc-text
        0
        (if (> (string.string-length doc-text) 240)
          240
          (string.string-length doc-text))))
    ",\"sourceLine\":"
    (string.int->string source-line)
    "}"))

(define (doc-html-search-item-record
  [page : (& str)]
  [path : (& str)]
  [item : (& doc_extract.DocItem)])
  (:cold) : String
  (match item
    [(Item kind name doc-text _ line)
      (let
        [identity : String (doc_render.doc-render-item-anchor path item)]
        (doc-html-search-record
          identity
          (& (doc_extract.doc-kind-name kind))
          name
          path
          (& (string.concat3-borrowed page "#" identity))
          (& (doc_extract.doc-item-search-signature item))
          doc-text
          line))]))

(define (doc-html-search-members
  [out : text_buf.TextBuf]
  [page : (& str)]
  [path : (& str)]
  [item : (& item doc_extract.DocItem)])
  (:cold) : text_buf.TextBuf
  (let
    [members : (__tl_dyn-array doc_extract.DocPublicMember)
      (doc_extract.doc-item-public-members item)]
    (when (= (array-length members) 0) (return out))
    (match item
      [(Item parent-kind owner _ _ _)
        (let
          [kind : String (doc_render.doc-render-member-kind parent-kind)]
          (for [member (& members)]
            (let
              [identity : String
                (doc_render.doc-render-member-anchor
                  path
                  (& kind)
                  owner
                  (& member.name))]
              (text_buf.append! out ",")
              (text_buf.append!
                out
                (doc-html-search-record
                  (& identity)
                  (& kind)
                  (& (string.concat3-borrowed owner "." (& member.name)))
                  path
                  (& (string.concat3-borrowed page "#" (& identity)))
                  ""
                  ""
                  member.source-line)))))])
    out))

;; Emit one module record followed by its declarations. The caller supplies
;; modules in deterministic site order and wraps the records in a JSON array.
(define (doc-html-search-records-for-module
  [page : String]
  [module : doc_render.DocModule])
  (:cold) : String
  (match module
    [(Module path docs)
      (match docs
        [(Extraction doc-text items)
          (let
            [anchor : String (doc_render.doc-render-anchor path)]
            [out : text_buf.TextBuf (text_buf.empty)]
            (text_buf.append!
              out
              (doc-html-search-record
                anchor
                "module"
                path
                path
                (& (string.concat3-borrowed page "#" anchor))
                ""
                doc-text
                1))
            (for [item (doc_item_vec.view (& items))]
              (text_buf.append! out ",")
              (text_buf.append!
                out
                (doc-html-search-item-record page path item))
              (set! out (doc-html-search-members out page path item)))
            (text_buf.render out))])]))

(define (doc-html-module-nav [modules : (& modules doc_module_vec.Vec)])
  (:cold) : String
  (if (= (doc_module_vec.len modules) 0)
    "<p class=\"tl-doc-empty\">No modules.</p>\n"
    (let
      [out : text_buf.TextBuf (text_buf.empty)]
      (text_buf.append!
        out
        "<nav class=\"tl-doc-module-nav\" aria-label=\"Modules\">\n<h2>Modules</h2>\n<ul>\n")
      (for [module (doc_module_vec.view modules)]
        (match module
          [(Module path _)
            (text_buf.append!
              out
              (str_cat.str-cat
                "<li><a href=\"#"
                (doc_render.doc-render-anchor path)
                "\">"
                (doc-html-escape path)
                "</a></li>\n"))]))
      (text_buf.append! out "</ul>\n</nav>\n")
      (text_buf.render out))))

(define (doc-html-module-section-with-source-url
  [module : doc_render.DocModule]
  [source-url : String])
  (:cold) : String
  (doc-html-module-section-render module source-url true))

(define (doc-html-module-section-render
  [module : (& doc_render.DocModule)]
  [source-url : (& str)]
  [show-representation? : bool])
  (:cold) : String
  (match module
    [(Module path docs)
      (match docs
        [(Extraction doc-text items)
          (let
            [anchor : String (doc_render.doc-render-anchor path)]
            [escaped-path : String (doc-html-escape path)]
            (str_cat.str-cat
              "<section class=\"tl-doc-module\" data-module-identity=\""
              (string.copy (& escaped-path))
              "\" id=\""
              (string.copy (& anchor))
              "\">\n<h2><a href=\"#"
              anchor
              "\">"
              (string.copy (& escaped-path))
              "</a></h2>\n<p class=\"tl-doc-source\">"
              (if (= (string.string-length source-url) 0)
                (str_cat.str-cat "<code>" escaped-path "</code>")
                (str_cat.str-cat
                  "<a class=\"tl-doc-source-link\" href=\""
                  (doc-html-escape source-url)
                  "\"><code>"
                  escaped-path
                  "</code></a>"))
              "</p>\n"
              (doc-html-doc-block
                "tl-doc-module-text"
                doc-text
                "No module docs.")
              (doc-html-item-nav path items)
              (doc-html-items path source-url items show-representation?)
              "</section>\n"))])]))

(define (doc-html-module-sections [modules : (& modules doc_module_vec.Vec)])
  (:cold) : String
  (let
    [out : text_buf.TextBuf (text_buf.empty)]
    (for [module (doc_module_vec.view modules)]
      (text_buf.append! out (doc-html-module-section-render module "" false)))
    (text_buf.render out)))

(define (doc-html-render-module-page
  [path : String]
  [docs : doc_extract.DocExtraction])
  (:cold) : String
  (let
    [title : String (string.concat3-borrowed "TypeLisp API: " path "")]
    (str_cat.str-cat
      (doc-html-page-open title)
      (doc-html-header "TypeLisp API" path)
      "<main>\n"
      (doc-html-module-section-render (& (Module path docs)) "" true)
      "</main>\n"
      (doc-html-page-close))))

(define (doc-html-render-source [path : String] [source : String])
  (:cold) : String
  (doc-html-render-module-page path (doc_extract.doc-extract-source source)))

(define (doc-html-render-module-graph [modules : doc_module_vec.Vec])
  (:cold) : String
  (str_cat.str-cat
    (doc-html-page-open "TypeLisp API")
    (doc-html-header "TypeLisp API" "module index")
    (doc-html-module-nav modules)
    "<main>\n"
    (doc-html-module-sections modules)
    "</main>\n"
    (doc-html-page-close)))

(defmacro (doc-html-require-contains
  [rendered : Expr]
  [needle : Expr]
  [message : Expr]) : Expr
  `(if (stdlib.string.contains ,rendered ,needle)
    true
    (io.panic ,message)))