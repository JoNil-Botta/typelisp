;; doc_render.tl - Deterministic Markdown renderer for extracted docs.
;;
;; The extractor exposes module docs and documented top-level items. It
;; does not expose undocumented declarations as separate records, so this
;; renderer emits exactly the declarations present in the extracted model.
(import stdlib.iterator)
(import stdlib.text_buf)
(import stdlib.str_cat_runtime as str_cat)
(import doc_extract)
(import stdlib.string)
(import stdlib.vector)
(import stdlib.hashmap)

(defenum DocModule
  (Module String doc_extract.DocExtraction))

(import (vector.vector DocModule core) as doc_module_vec)
(import (vector.vector doc_extract.DocItem core) as doc_item_vec)
(import (hashmap.hashmap String i64) as doc_identity_map)

(define (doc-module-fallback)
  (:cold) : DocModule
  (Module "" (doc_extract.doc-extraction-empty)))

(define (doc-module-list-count [modules : (& modules doc_module_vec.Vec)])
  (:cold) : i64
  (doc_module_vec.len (& modules)))

(define (doc-module-copy [module : (& module DocModule)])
  (:cold) : DocModule
  (match module
    [(Module path docs)
      (match docs
        [(doc_extract.Extraction module-doc items)
          (let
            [count : i64 (doc_item_vec.len items)]
            [copied : doc_item_vec.Vec (doc_item_vec.with-capacity count)]
            (for [i (iterator.range 0 count)]
              (doc_item_vec.push-ref!
                (&mut copied)
                (doc_extract.doc-item-list-ref items i)))
            (Module
              (string.copy path)
              (doc_extract.Extraction (string.copy module-doc) copied)))])]))

(define (doc-module-list-ref
  [modules : (& modules doc_module_vec.Vec)]
  [index : i64])
  (:cold) : DocModule
  (if (and (>= index 0) (< index (doc_module_vec.len modules)))
    (let
      [view : (& modules (Slice DocModule)) (doc_module_vec.view modules)]
      (doc-module-copy (& (array-ref view index))))
    (doc-module-fallback)))

(define (doc-module-list-append
  [left : (& left doc_module_vec.Vec)]
  [right : (& right doc_module_vec.Vec)])
  (:cold) : doc_module_vec.Vec
  (let
    [out : doc_module_vec.Vec
      (doc_module_vec.with-capacity
        (+ (doc_module_vec.len left) (doc_module_vec.len right)))]
    (for [module (doc_module_vec.view left)]
      (doc_module_vec.push-ref! (&mut out) (doc-module-copy module)))
    (for [module (doc_module_vec.view right)]
      (doc_module_vec.push-ref! (&mut out) (doc-module-copy module)))
    out))

(define (doc-module-path [module : DocModule])
  (:cold) : String
  (match module
    [(Module path _) path]))

(define (doc-module-docs [module : DocModule])
  (:cold) : doc_extract.DocExtraction
  (match module
    [(Module _ docs) docs]))

(define (doc-render-alpha? [c : char])
  (:cold) : bool
  (or (and (>= c 'A') (<= c 'Z')) (and (>= c 'a') (<= c 'z'))))

(define (doc-render-digit? [c : char])
  (:cold) : bool
  (and (>= c '0') (<= c '9')))

(define (doc-render-anchor-char? [c : char])
  (:cold) : bool
  (or (doc-render-alpha? c) (doc-render-digit? c) (= c '-')))

(define (doc-render-hex-digit [value : i64])
  (:cold) : String
  (string.substring "0123456789abcdef" value 1))

;; One field of a canonical anchor. ASCII letters, digits and `-` stand for
;; themselves; every other byte, `_` and `.` included, is `_` followed by its two
;; lowercase hex digits. The escape is fixed-width and escapes its own marker, so
;; the encoding is injective, and a field never contains `.`, which frames the
;; fields of an item identity. The alphabet needs no escaping in an HTML id or
;; a URL fragment.
(define (doc-render-anchor-field [text : (& text str)])
  (:cold) : String
  (let
    [out : text_buf.TextBuf (text_buf.empty)]
    (for [i (iterator.range 0 (string.string-length text))]
      (let
        [c : char (string.string-ref text i)]
        (if (doc-render-anchor-char? c)
          (text_buf.append! out (string.substring text i 1))
          (let
            [code : i64 (cast c : i64)]
            (text_buf.append! out "_")
            (text_buf.append! out (doc-render-hex-digit (/ code 16)))
            (text_buf.append! out (doc-render-hex-digit (% code 16)))))))
    (text_buf.render out)))

(define (doc-render-anchor [name : (& name str)])
  (:cold) : String
  (str_cat.str-cat "tl-" (doc-render-anchor-field name)))

;; Canonical declaration identity shared by HTML, search metadata, generated
;; doc-site sections and future semantic/LSP links: the module path, kind and
;; public name as separate anchor fields joined by `.`. Module + kind + name is
;; unique for source declarations.
(define (doc-render-identity-anchor
  [module-path : (& module-path str)]
  [kind-name : (& kind-name str)]
  [name : (& name str)])
  (:cold) : String
  (str_cat.str-cat
    "tl-"
    (doc-render-anchor-field module-path)
    "."
    (doc-render-anchor-field kind-name)
    "."
    (doc-render-anchor-field name)))

(define (doc-render-member-kind [parent-kind : doc_extract.DocItemKind])
  (:cold) : String
  (match parent-kind
    [(DefStruct) "struct-field"]
    [_ "enum-variant"]))

(define (doc-render-member-anchor
  [path : (& str)]
  [kind : (& str)]
  [owner : (& str)]
  [name : (& str)])
  (:cold) : String
  (str_cat.str-cat
    (doc-render-identity-anchor path kind owner)
    "."
    (doc-render-anchor-field name)))

;; Synthetic generated imports add their form as a fourth field, because a
;; generated module can expose more than one import record.
(define (doc-render-item-anchor
  [module-path : (& str)]
  [item : (& doc_extract.DocItem)])
  (:cold) : String
  (match item
    [(Item kind name _ signature _)
      (let
        [base : String
          (doc-render-identity-anchor
            module-path
            (doc_extract.doc-kind-name kind)
            name)]
        (match kind
          [(GeneratedImport)
            (str_cat.str-cat base "." (doc-render-anchor-field signature))]
          [_ base]))]))

(defenum ResultDocModuleGraph
  (:must-use)
  (Ok doc_module_vec.Vec)
  (Err String))

(defenum ResultDocModule
  (:must-use)
  (Ok DocModule)
  (Err String))

(defenum ResultDocModuleMerge
  (:must-use)
  (Ok)
  (Err String))

(defenum ResultDocItemMerge
  (:must-use)
  (Ok doc_extract.DocItem)
  (Err String))

(defenum DocMergedText
  (Merged String)
  (Conflict))

;; Two contributions of one text agree when they are equal or one is empty; the
;; non-empty side wins, so a placeholder is enriched and never overwrites.
(define (doc-module-merge-text [kept : (& kept str)] [next : (& next str)])
  (:cold) : DocMergedText
  (cond
    [(= (string.string-length next) 0) (Merged (string.copy kept))]
    [(or (= (string.string-length kept) 0) (string.eq kept next))
      (Merged (string.copy next))]
    [else (Conflict)]))

(define (doc-module-conflict [path : (& path str)] [what : (& what str)])
  (:cold) : String
  (str_cat.str-cat
    "doc: module `"
    (string.copy path)
    "` has conflicting "
    (string.copy what)
    "\n"))

(define (doc-item-conflict
  [path : (& path str)]
  [item : (& item doc_extract.DocItem)]
  [what : (& what str)])
  (:cold) : String
  (match item
    [(Item kind name _ _ _)
      (doc-module-conflict
        path
        (&
          (str_cat.str-cat
            (string.copy what)
            " for "
            (doc_extract.doc-kind-name kind)
            " `"
            (string.copy name)
            "`")))]))

(define (doc-item-merge
  [path : (& path str)]
  [kept : (& kept doc_extract.DocItem)]
  [next : (& next doc_extract.DocItem)])
  (:cold) : ResultDocItemMerge
  (match kept
    [(Item kind name kept-doc kept-signature kept-line)
      (match next
        [(Item _ _ next-doc next-signature next-line)
          (cond
            [(not (string.eq kept-signature next-signature))
              (Err (doc-item-conflict path kept "signatures"))]
            [(and (> kept-line 0) (> next-line 0) (!= kept-line next-line))
              (Err (doc-item-conflict path kept "source lines"))]
            [else
              (match (doc-module-merge-text kept-doc next-doc)
                [(Conflict) (Err (doc-item-conflict path kept "docs"))]
                [(Merged doc-text)
                  (Ok
                    (Item
                      kind
                      (string.copy name)
                      doc-text
                      (string.copy kept-signature)
                      (if (> kept-line 0)
                        kept-line
                        next-line)))])])])]))

;; Adds `item` to `items` unless its canonical identity is already there, in
;; which case the two contributions are merged in place.
(define (doc-module-merge-item!
  [path : (& path str)]
  [item : (& item doc_extract.DocItem)]
  [seen : (&mut seen doc_identity_map.Map)]
  [items : (&mut items doc_item_vec.Vec)])
  (:cold) : ResultDocModuleMerge
  (let
    [anchor : String (doc-render-item-anchor path item)]
    [index : i64
      (doc_identity_map.lookup-value-or
        (doc_identity_map.get-borrowed (& (deref seen)) (& anchor))
        -1)]
    (if (< index 0)
      (begin
        (doc_identity_map.insert-ref!
          seen
          anchor
          (doc_item_vec.len (& (deref items))))
        (doc_item_vec.push-ref! items (doc_extract.doc-item-copy item)))
      (let
        [merged : doc_extract.DocItem
          (let
            [view : (& items (Slice doc_extract.DocItem))
              (doc_item_vec.view (& (deref items)))]
            (try (doc-item-merge path (& (array-ref view index)) item)))]
        (doc_item_vec.set-ref! items index merged)))
    (Ok)))

;; Merges the contributions chained from `first` through `next-member`.
(define (doc-module-group-merge
  [modules : (& modules (Slice DocModule))]
  [next-member : (& next-member (__tl_dyn-array i64))]
  [first : i64])
  (:cold) : ResultDocModule
  (let
    [path : String
      (match (& (array-ref modules first))
        [(Module first-path _) (string.copy first-path)])]
    [module-doc : String ""]
    [imports : doc_item_vec.Vec (doc_item_vec.new)]
    [items : doc_item_vec.Vec (doc_item_vec.new)]
    [seen : doc_identity_map.Map (doc_identity_map.new)]
    [member : i64 first]
    (while (>= member 0)
      (match (& (array-ref modules member))
        [(Module _ docs)
          (match docs
            [(Extraction member-doc member-items)
              (match (doc-module-merge-text (& module-doc) member-doc)
                [(Conflict)
                  (return (Err (doc-module-conflict (& path) "module docs")))]
                [(Merged text) (set! module-doc text)])
              (for [item (doc_item_vec.view member-items)]
                (match item
                  [(Item (GeneratedImport) _ _ _ _)
                    (try
                      (doc-module-merge-item!
                        (& path)
                        item
                        (&mut seen)
                        (&mut imports)))]
                  [_
                    (try
                      (doc-module-merge-item!
                        (& path)
                        item
                        (&mut seen)
                        (&mut items)))]))])])
      (set! member (array-ref next-member member)))
    (for [item (doc_item_vec.view (& items))]
      (doc_item_vec.push-ref! (&mut imports) (doc_extract.doc-item-copy item)))
    (Ok (Module path (doc_extract.Extraction module-doc imports)))))

;; The documentation graph has one section per module path and one item per
;; canonical identity. Generated expansion contributes a module once per
;; declaration run, example and source doc, so contributions are merged here,
;; before any renderer: first-seen module order and first-seen item order, with
;; a module's generated import records ahead of its declarations. Contributions
;; of one identity must agree on signature, docs and source line; an empty doc
;; takes the other side's text. A path with a single contribution is copied
;; unchanged.
(define (doc-module-list-consolidate [modules : (& modules doc_module_vec.Vec)])
  (:cold) : ResultDocModuleGraph
  (let
    [count : i64 (doc_module_vec.len modules)]
    [view : (& modules (Slice DocModule)) (doc_module_vec.view modules)]
    [groups : doc_identity_map.Map (doc_identity_map.with-capacity count)]
    [group-first : (__tl_dyn-array i64) (__tl_make-array i64 count)]
    [group-last : (__tl_dyn-array i64) (__tl_make-array i64 count)]
    [next-member : (__tl_dyn-array i64) (__tl_make-array i64 count)]
    [group-count : i64 0]
    (for [i (iterator.range 0 count)]
      (set! (array-ref next-member i) -1)
      (match (& (array-ref view i))
        [(Module path _)
          (let
            [group : i64
              (doc_identity_map.lookup-value-or
                (doc_identity_map.get-borrowed (& groups) path)
                -1)]
            (if (< group 0)
              (begin
                (doc_identity_map.insert-ref!
                  (&mut groups)
                  (string.copy path)
                  group-count)
                (set! (array-ref group-first group-count) i)
                (set! (array-ref group-last group-count) i)
                (+= group-count 1))
              (begin
                (set! (array-ref next-member (array-ref group-last group)) i)
                (set! (array-ref group-last group) i))))]))
    (let
      [out : doc_module_vec.Vec (doc_module_vec.with-capacity group-count)]
      (for [group (iterator.range 0 group-count)]
        (let
          [first : i64 (array-ref group-first group)]
          (doc_module_vec.push-ref!
            (&mut out)
            (if (< (array-ref next-member first) 0)
              (doc-module-copy (& (array-ref view first)))
              (try (doc-module-group-merge view (& next-member) first))))))
      (Ok out))))

(define (doc-render-escape-markdown [text : (& str)])
  (:cold) : String
  (let
    [out : text_buf.TextBuf (text_buf.empty)]
    (for [i (iterator.range 0 (string.string-length text))]
      (let
        [c : char (string.string-ref text i)]
        (text_buf.append!
          out
          (cond
            [(= c '&') "&amp;"]
            [(= c '<') "&lt;"]
            [(= c '>') "&gt;"]
            [(= c '\\') "\\\\"]
            [(= c '`') "\\`"]
            [(= c '[') "\\["]
            [(= c ']') "\\]"]
            [(= c '*') "\\*"]
            [(= c '_') "\\_"]
            [(= c '#') "\\#"]
            [(= c '|') "\\|"]
            [else (string.substring text i 1)]))))
    (text_buf.render out)))

(define (doc-render-code-block [source : String])
  (:cold) : String
  (str_cat.str-cat "```typelisp\n" source "\n```\n"))

(define (doc-render-module-doc [module-doc : (& str)])
  (:cold) : String
  (if (= (string.string-length module-doc) 0)
    "_No module docs._\n\n"
    (str_cat.str-cat (doc-render-escape-markdown module-doc) "\n\n")))

(define (doc-render-item
  [item : (& doc_extract.DocItem)]
  [path : (& str)]
  [module? : bool])
  (:cold) : String
  (match item
    [(Item kind name doc-text _ _)
      (str_cat.str-cat
        "<a id=\""
        (if (or
          module?
          (match kind
            [(ImportAlias) true]
            [_ false]))
          (doc-render-item-anchor path item)
          (doc-render-anchor name))
        "\"></a>\n\n### "
        (doc-render-escape-markdown name)
        "\n\nKind: "
        (doc_extract.doc-kind-name kind)
        "\n\n"
        (doc-render-code-block (doc_extract.doc-item-public-signature item))
        "\n"
        (if (= (string.string-length doc-text) 0)
          "_No item docs._\n"
          (str_cat.str-cat (doc-render-escape-markdown doc-text) "\n"))
        "\n")]))

(define (doc-render-items
  [items : (& items doc_item_vec.Vec)]
  [path : (& str)]
  [module? : bool])
  (:cold) : String
  (if (= (doc_item_vec.len items) 0)
    "_No documented declarations._\n"
    (let
      [out : text_buf.TextBuf (text_buf.empty)]
      (for [item (doc_item_vec.view items)]
        (text_buf.append! out (doc-render-item item path module?)))
      (text_buf.render out))))

(define (doc-render-markdown [docs : doc_extract.DocExtraction])
  (:cold) : String
  (match docs
    [(Extraction module-doc items)
      (str_cat.str-cat
        "# TypeLisp Documentation\n\n"
        (doc-render-module-doc module-doc)
        "## Items\n\n"
        (doc-render-items items "" false))]))

(define (doc-render-module-nav [modules : (& modules doc_module_vec.Vec)])
  (:cold) : String
  (let
    [out : text_buf.TextBuf (text_buf.empty)]
    (for [module (doc_module_vec.view modules)]
      (match module
        [(Module path _)
          (text_buf.append!
            out
            (str_cat.str-cat
              "- ["
              (doc-render-escape-markdown path)
              "](#"
              (doc-render-anchor path)
              ")\n"))]))
    (text_buf.render out)))

(define (doc-render-module-section [module : (& DocModule)])
  (:cold) : String
  (match module
    [(Module path docs)
      (match docs
        [(Extraction module-doc items)
          (let
            [escaped-path : String (doc-render-escape-markdown path)]
            (str_cat.str-cat
              "<a id=\""
              (doc-render-anchor path)
              "\"></a>\n\n## "
              (string.copy (& escaped-path))
              "\n\nSource: "
              (str_cat.str-cat "`" escaped-path "`")
              "\n\n"
              (doc-render-module-doc module-doc)
              (doc-render-items items path true)))])]))

(define (doc-render-module-sections [modules : (& modules doc_module_vec.Vec)])
  (:cold) : String
  (let
    [out : text_buf.TextBuf (text_buf.empty)]
    (for [module (doc_module_vec.view modules)]
      (text_buf.append! out (doc-render-module-section module)))
    (text_buf.render out)))

(define (doc-render-module-graph-markdown
  [modules : (& modules doc_module_vec.Vec)])
  (:cold) : String
  (str_cat.str-cat
    "# TypeLisp Documentation\n\n"
    "## Modules\n\n"
    (doc-render-module-nav modules)
    "\n"
    (doc-render-module-sections modules)))