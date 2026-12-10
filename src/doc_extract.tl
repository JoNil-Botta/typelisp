;; doc_extract.tl - Self-hosted TypeLisp doc comment extractor.
;;
;; Public docs use explicit semicolon markers at the start of a line (after
;; spaces and tabs), following SPEC.md section 2.2:
;;   ;#   module/file doc line, collected separately
;;   ;:   outer item doc line, attached to the next supported top-level item
;; `;;` and `;` ordinary comments are ignored, and so is any comment that
;; follows code on the same line.
;;
;; Lines end at LF, CRLF or a lone CR; the break is never part of a doc line.
;; Lines of only spaces and tabs are skipped: they neither add doc text nor
;; clear pending item docs, so `typelisp fmt`, which deletes blank lines inside
;; a comment run, never changes which item a doc attaches to. Ordinary comment
;; lines, module docs, unsupported top-level forms, and other source text clear
;; pending item docs. Pending item docs at EOF are ignored. Declaration
;; identities are read from the captured top-level form using lexer symbol
;; boundaries so original source text remains available as the item signature.
(import cli_event_core as events)
(import compiler_diagnostic as cdiag)
(import stdlib.io)
(import stdlib.byte_buf)
(import stdlib.iterator)
(import lex as lexer)
(import stdlib.set)
(import stdlib.str_cat_runtime as str_cat)
(import cli_option_core as cli_option)
(import stdlib.string)
(import stdlib.text_buf)
(import source_text_core as source_text)
(import stdlib.vector)

(defenum DocItemKind
  (Define)
  (Function)
  (Extern)
  (DefEnum)
  (DefStruct)
  (DefMacro)
  (GeneratedImport)
  (ImportAlias))

(defenum DocItem
  ;; `source-line` is one-based for source declarations and zero for synthetic
  ;; declarations produced from expanded ASTs.
  (Item DocItemKind String String String i64))

(import (vector.vector DocItem core) as doc_item_vec)
(import (set.set String) as doc_alias_set)

(defenum DocExtraction
  (Extraction String doc_item_vec.Vec))

;; The documented declarations one source has published so far. Doc output and
;; doctest collection share it, so an item's examples run once per published
;; item.
(defstruct DocPublishedDecls
  (aliases doc_alias_set.Set))

(define (doc-published-decls)
  (:cold) : DocPublishedDecls
  (DocPublishedDecls (doc_alias_set.new)))

;; Record a documented declaration and say whether it is published. An import
;; alias publishes its first documented occurrence only.
(define (doc-publish-decl!
  [published : (&mut published DocPublishedDecls)]
  [kind : (& DocItemKind)]
  [name : (& name str)])
  (:cold) : bool
  (match kind
    [(ImportAlias)
      (let
        [count : i64 (doc_alias_set.len (& published.aliases))]
        (doc_alias_set.insert-ref! (&mut published.aliases) (string.copy name))
        (< count (doc_alias_set.len (& published.aliases))))]
    [_ true]))

(define (doc-extraction-empty)
  (:cold) : DocExtraction
  (Extraction "" (doc_item_vec.new)))

(defenum DocMaybeDeclInfo
  (No)
  (DocDeclInfo DocItemKind String))

(define (doc-kind-tag [kind : DocItemKind])
  (:cold) : i64
  (match kind
    [(Define) 1]
    [(Function) 2]
    [(Extern) 3]
    [(DefEnum) 4]
    [(DefStruct) 5]
    [(DefMacro) 6]
    [(GeneratedImport) 7]
    [(ImportAlias) 8]))

(define (doc-kind-name [kind : DocItemKind])
  (:cold) : String
  (match kind
    [(Define) "define"]
    [(Function) "define-function"]
    [(Extern) "extern"]
    [(DefEnum) "defenum"]
    [(DefStruct) "defstruct"]
    [(DefMacro) "defmacro"]
    [(GeneratedImport) "generated-module-import"]
    [(ImportAlias) "import-alias"]))

(define (doc-item-name [item : DocItem])
  (:cold) : String
  (match item
    [(Item _ name _ _ _) name]))

(define (doc-item-signature [item : DocItem])
  (:cold) : String
  (match item
    [(Item _ _ _ signature _) signature]))

(define (doc-item-source-line [item : DocItem])
  (:cold) : i64
  (match item
    [(Item _ _ _ _ source-line) source-line]))

(define (doc-item-fallback)
  (:cold) : DocItem
  (Item (Define) "" "" "" 0))

(define (doc-item-copy [item : (& item DocItem)])
  (:cold) : DocItem
  (match item
    [(Item kind name doc-text signature source-line)
      (Item
        kind
        (string.copy name)
        (string.copy doc-text)
        (string.copy signature)
        source-line)]))

(define (doc-item-list-count [items : (& items doc_item_vec.Vec)])
  (:cold) : i64
  (doc_item_vec.len (& items)))

(define (doc-item-list-ref [items : (& items doc_item_vec.Vec)] [index : i64])
  (:cold) : DocItem
  (if (and (>= index 0) (< index (doc_item_vec.len items)))
    (let
      [view : (& items (Slice DocItem)) (doc_item_vec.view items)]
      (doc-item-copy (& (array-ref view index))))
    (doc-item-fallback)))

(define (doc-item-array-to-list [items : (__tl_dyn-array DocItem)])
  (:cold) : doc_item_vec.Vec
  (let
    [out : doc_item_vec.Vec (doc_item_vec.with-capacity (array-length items))]
    (for [item (& items)]
      (doc_item_vec.push-ref! (&mut out) (doc-item-copy item)))
    out))

(define (doc-inline-space? [c : char])
  (:cold) : bool
  (or (= c ' ') (= c '\t')))

(define (doc-first-nonspace [src : (& src str)] [start : i64] [end : i64])
  (:cold) : i64
  (let
    [i : i64 start]
    [keep : bool true]
    (while keep
      (if (< i end)
        (if (doc-inline-space? (string.string-ref src i))
          (+= i 1)
          (set! keep false))
        (set! keep false)))
    i))

(define (doc-append-line
  [current : String]
  [has-current : bool]
  [line : String])
  (:cold) : String
  (if has-current
    (str_cat.str-cat current "\n" line)
    line))

(define (doc-comment-body
  [src : (& src str)]
  [line-start : i64]
  [line-end : i64]
  [prefix-len : i64])
  (:cold) : String
  (let
    [body-start : i64 (+ line-start prefix-len)]
    (when
      (and (< body-start line-end) (= (string.string-ref src body-start) ' '))
      (+= body-start 1))
    (string.substring src body-start (- line-end body-start))))

(define (doc-scan-string-end [src : (& src str)] [start : i64] [n : i64])
  (:cold) : i64
  (let
    [i : i64 (+ start 1)]
    [escaped : bool false]
    [keep : bool true]
    (while keep
      (if (< i n)
        (let
          [c : char (string.string-ref src i)]
          (cond
            [escaped
              (set! escaped false)
              (+= i 1)]
            [(= c '\\')
              (set! escaped true)
              (+= i 1)]
            [(= c '"')
              (+= i 1)
              (set! keep false)]
            [else (+= i 1)]))
        (set! keep false)))
    i))

(define (doc-scan-form-end [src : (& src str)] [start : i64] [n : i64])
  (:cold) : i64
  (let
    [i : i64 start]
    [depth : i64 0]
    [keep : bool true]
    (while keep
      (if (< i n)
        (let
          [c : char (string.string-ref src i)]
          (cond
            [(= c ';')
              (set!
                i
                (source_text.next-line-start src (source_text.line-end src i)))]
            [(= c '"') (set! i (doc-scan-string-end src i n))]
            [(= c '\'')
              (set! i (source_text.source-text-skip-char-literal src i n))]
            [(or (= c '(') (= c '['))
              (+= depth 1)
              (+= i 1)]
            [(or (= c ')') (= c ']'))
              (-= depth 1)
              (+= i 1)
              (if (<= depth 0)
                (set! keep false)
                (set! keep keep))]
            [else (+= i 1)]))
        (set! keep false)))
    i))

(define (doc-decl-symbol-start? [src : (& src str)] [idx : i64] [n : i64])
  (:cold) : bool
  (if (< idx n)
    (let
      [c : char (string.string-ref src idx)]
      (and
        (lexer.is-symbol-char c)
        (!= c ':')
        (not (lexer.is-digit c))
        (not (lexer.negative-number-start? src idx n))))
    false))

(define (doc-decl-next-token [src : (& src str)] [idx : i64] [n : i64])
  (:cold) : i64
  (let
    [i : i64 idx]
    [keep : bool true]
    (while keep
      (if (< i n)
        (let
          [c : char (string.string-ref src i)]
          (cond
            [(source_text.source-text-space? c) (+= i 1)]
            [(= c ';')
              (set!
                i
                (source_text.next-line-start src (source_text.line-end src i)))]
            [else (set! keep false)]))
        (set! keep false)))
    i))

(define (doc-info-after-name
  [kind : DocItemKind]
  [src : (& src str)]
  [idx : i64])
  (:cold) : DocMaybeDeclInfo
  (let
    [n : i64 (string.string-length src)]
    [name-idx : i64 (doc-decl-next-token src idx n)]
    (if (doc-decl-symbol-start? src name-idx n)
      (DocDeclInfo
        kind
        (string.substring
          src
          name-idx
          (- (lexer.scan-symbol-end src name-idx n) name-idx)))
      (No))))

(define (doc-info-after-form-head
  [list-kind : DocItemKind]
  [bare-kind : DocItemKind]
  [allow-bare? : bool]
  [src : (& src str)]
  [idx : i64])
  (:cold) : DocMaybeDeclInfo
  (let
    [n : i64 (string.string-length src)]
    [next : i64 (doc-decl-next-token src idx n)]
    (cond
      [(and (< next n) (= (string.string-ref src next) '('))
        (doc-info-after-name list-kind src (+ next 1))]
      [allow-bare? (doc-info-after-name bare-kind src next)]
      [else (No)])))

;; Where the symbol operand of an `import` form whose head ends at `idx`
;; starts, or -1 when the operand is not a symbol.
(define (doc-import-operand-start [src : (& src str)] [idx : i64] [n : i64])
  (:cold) : i64
  (let
    [operand : i64 (doc-decl-next-token src idx n)]
    (if (doc-decl-symbol-start? src operand n)
      operand
      -1)))

;; Publish written aliases of source imports. A bare dotted operand cannot
;; distinguish a default module alias from an imported item without resolution.
(define (doc-info-after-import [src : (& src str)] [idx : i64])
  (:cold) : DocMaybeDeclInfo
  (let
    [n : i64 (string.string-length src)]
    [operand : i64 (doc-import-operand-start src idx n)]
    (when (< operand 0) (return No))
    (let
      [as-start : i64
        (doc-decl-next-token src (lexer.scan-symbol-end src operand n) n)]
      [as-end : i64 (lexer.scan-symbol-end src as-start n)]
      (if (and
        (= as-end (+ as-start 2))
        (string.is-string-prefix-at src "as" as-start))
        (doc-info-after-name ImportAlias src as-end)
        No))))

;; The dotted operand of an `(import operand ...)` form, or "" when the operand
;; is not a symbol.
(define (doc-import-operand [src : (& src str)])
  (:cold) : String
  (let
    [n : i64 (string.string-length src)]
    [head : i64 (doc-decl-next-token src (+ (doc-decl-next-token src 0 n) 1) n)]
    [operand : i64
      (doc-import-operand-start src (lexer.scan-symbol-end src head n) n)]
    (if (< operand 0)
      ""
      (string.substring
        src
        operand
        (- (lexer.scan-symbol-end src operand n) operand)))))

(define (doc-decl-info-at-list [src : (& src str)] [open-idx : i64])
  (:cold) : DocMaybeDeclInfo
  (let
    [n : i64 (string.string-length src)]
    (if (if (< open-idx n)
      (= (string.string-ref src open-idx) '(')
      false)
      (let
        [head-idx : i64 (doc-decl-next-token src (+ open-idx 1) n)]
        (if (doc-decl-symbol-start? src head-idx n)
          (let
            [after-head : i64 (lexer.scan-symbol-end src head-idx n)]
            [head : String
              (string.substring src head-idx (- after-head head-idx))]
            (cond
              [(string.eq head "define")
                (doc-info-after-form-head
                  (Function)
                  (Define)
                  true
                  src
                  after-head)]
              [(string.eq head "extern")
                (doc-info-after-form-head (Extern) (Extern) true src after-head)]
              [(string.eq head "defenum")
                (doc-info-after-name (DefEnum) src after-head)]
              [(string.eq head "defstruct")
                (doc-info-after-name (DefStruct) src after-head)]
              [(string.eq head "defmacro")
                (doc-info-after-form-head
                  (DefMacro)
                  (DefMacro)
                  false
                  src
                  after-head)]
              [(string.eq head "import") (doc-info-after-import src after-head)]
              [else (No)]))
          (No)))
      (No))))

(define (doc-decl-info [signature : (& signature str)])
  (:cold) : DocMaybeDeclInfo
  (let
    [n : i64 (string.string-length signature)]
    [open-idx : i64 (doc-decl-next-token signature 0 n)]
    (doc-decl-info-at-list signature open-idx)))

;; The extractor keeps the written signature for module pages and doc
;; expansion. Public renderers scan only immediate metadata forms, so
;; parentheses in a field type or comments cannot act as opacity markers.
(define (doc-list-start? [src : (& src str)] [start : i64] [end : i64])
  (:cold) : bool
  (and
    (< start end)
    (let
      [c : char (string.string-ref src start)]
      (or (= c '(') (= c '[')))))

(define (doc-decl-part-end [src : (& src str)] [start : i64] [end : i64])
  (:cold) : i64
  (if (doc-list-start? src start end)
    (doc-scan-form-end src start end)
    (lexer.scan-symbol-end src start end)))

(define (doc-opaque-form? [src : (& src str)] [start : i64] [end : i64])
  (:cold) : bool
  (let
    [head : i64 (doc-decl-next-token src (+ start 1) end)]
    [after : i64 (lexer.scan-symbol-end src head end)]
    (and
      (< after end)
      (= (string.string-ref src start) '(')
      (= after (+ head 7))
      (string.is-string-prefix-at src ":opaque" head)
      (= (doc-decl-next-token src after end) (- end 1))
      (= (string.string-ref src (- end 1)) ')'))))

(define (doc-field-opaque? [src : (& src str)] [start : i64] [end : i64])
  (:cold) : bool
  (let
    [name : i64 (doc-decl-next-token src (+ start 1) end)]
    [ty : i64
      (doc-decl-next-token src (lexer.scan-symbol-end src name end) end)]
    [i : i64 (doc-decl-next-token src (doc-decl-part-end src ty end) end)]
    (while (doc-list-start? src i end)
      (let
        [next : i64 (doc-scan-form-end src i end)]
        (when (doc-opaque-form? src i next) (return true))
        (set! i (doc-decl-next-token src next end))))
    false))

(defenum DocAggregateOpacity
  (NoOpacity)
  (OpaqueAggregate)
  (OpaqueField i64 i64))

(define (doc-next-aggregate-opacity
  [src : (& src str)]
  [start : i64]
  [end : i64]
  [struct? : bool])
  (:cold) : DocAggregateOpacity
  (let
    [previous-end : i64 start]
    [i : i64 (doc-decl-next-token src start end)]
    (while (doc-list-start? src i end)
      (let
        [next : i64 (doc-scan-form-end src i end)]
        (when (doc-opaque-form? src i next) (return OpaqueAggregate))
        (when
          (and struct? (doc-field-opaque? src i next))
          (return (OpaqueField previous-end next)))
        (set! previous-end next)
        (set! i (doc-decl-next-token src next end))))
    NoOpacity))

(define (doc-struct-constructor-restricted?
  [src : (& src str)]
  [name-end : i64]
  [end : i64])
  (:cold) : bool
  (match (doc-next-aggregate-opacity src name-end end true)
    [(NoOpacity) false]
    [_ true]))

(define (doc-field-inline-comment-end
  [src : (& src str)]
  [after-field : i64]
  [end : i64])
  (:cold) : i64
  (let
    [i : i64 after-field]
    (while (and (< i end) (doc-inline-space? (string.string-ref src i)))
      (+= i 1))
    (if (and (< i end) (= (string.string-ref src i) ';'))
      (source_text.line-end src i)
      after-field)))

(define (doc-public-aggregate-signature
  [signature : String]
  [head : String]
  [name : String]
  [struct? : bool])
  (:cold) : String
  (let
    [n : i64 (string.string-length signature)]
    [open : i64 (doc-decl-next-token (& signature) 0 n)]
    [form-head : i64 (doc-decl-next-token (& signature) (+ open 1) n)]
    [name-start : i64
      (doc-decl-next-token
        (& signature)
        (lexer.scan-symbol-end (& signature) form-head n)
        n)]
    [prefix-end : i64 (lexer.scan-symbol-end (& signature) name-start n)]
    [copy-start : i64 0]
    [out : text_buf.TextBuf (text_buf.empty)]
    [opacity : DocAggregateOpacity
      (doc-next-aggregate-opacity (& signature) prefix-end n struct?)]
    (while true
      (match opacity
        [(OpaqueAggregate)
          (return (str_cat.str-cat "(" head " " name " (:opaque))"))]
        [(OpaqueField previous-end next)
          (text_buf.append!
            out
            (string.substring
              (& signature)
              copy-start
              (- previous-end copy-start)))
          (set! copy-start (doc-field-inline-comment-end (& signature) next n))
          (set!
            opacity
            (doc-next-aggregate-opacity (& signature) copy-start n struct?))]
        [(NoOpacity)
          (return
            (if (> copy-start 0)
              (text_buf.render
                (text_buf.append
                  out
                  (string.substring (& signature) copy-start (- n copy-start))))
              signature))]))
    signature))

(define (doc-item-public-signature [item : (& item DocItem)])
  (:cold) : String
  (match item
    [(Item kind name _ signature _)
      (match kind
        [(DefStruct)
          (doc-public-aggregate-signature
            (string.copy signature)
            "defstruct"
            (string.copy name)
            true)]
        [(DefEnum)
          (doc-public-aggregate-signature
            (string.copy signature)
            "defenum"
            (string.copy name)
            false)]
        [_ (string.copy signature)])]))

(define (doc-search-metadata-start?
  [src : (& src str)]
  [start : i64]
  [end : i64])
  (:cold) : bool
  (and
    (doc-list-start? src start end)
    (let
      [key : i64 (doc-decl-next-token src (+ start 1) end)]
      (and (< key end) (= (string.string-ref src key) ':')))))

;; The search index needs the declaration header and any written type, ending
;; before the implementation, initializer, or aggregate members.
(define (doc-search-signature-end [src : (& src str)] [kind : DocItemKind])
  (:cold) : i64
  (let
    [n : i64 (string.string-length src)]
    [open : i64 (doc-decl-next-token src 0 n)]
    [head : i64 (doc-decl-next-token src (+ open 1) n)]
    [start : i64 (doc-decl-next-token src (lexer.scan-symbol-end src head n) n)]
    [end : i64 (doc-decl-part-end src start n)]
    [next : i64 (doc-decl-next-token src end n)]
    (match kind
      [(DefStruct) (return end)]
      [(DefEnum) (return end)]
      [(Function)
        (while (doc-search-metadata-start? src next n)
          (set! end (doc-scan-form-end src next n))
          (set! next (doc-decl-next-token src end n)))]
      [_ unit])
    (if (and (< next n) (= (string.string-ref src next) ':'))
      (doc-decl-part-end src (doc-decl-next-token src (+ next 1) n) n)
      end)))

(define (doc-item-search-signature [item : (& item DocItem)])
  (:cold) : String
  (match item
    [(Item kind _ _ signature _)
      (match kind
        [(Extern) (string.copy signature)]
        [(or (GeneratedImport) (ImportAlias)) (string.copy signature)]
        [_
          (str_cat.str-cat
            (string.substring
              signature
              0
              (doc-search-signature-end signature kind))
            ")")])]))

(define (doc-newlines-between [src : (& src str)] [start : i64] [end : i64])
  (:cold) : i64
  (let
    [n : i64 (string.string-length src)]
    [count : i64 0]
    (for [i (iterator.range start end)]
      (when (source_text.source-text-line-break-end? src i n) (+= count 1)))
    count))

(defstruct DocPublicMember
  (name String)
  (source-line i64))

;; Scan the original form for source coordinates and reuse the opacity rules
;; used to render the public signature. Nested forms are skipped in one step.
(define (doc-item-public-members [item : (& item DocItem)])
  (:cold) : (__tl_dyn-array DocPublicMember)
  (let
    [members : (__tl_dyn-array DocPublicMember)
      (__tl_make-array DocPublicMember 0)]
    (match item
      [(Item kind _ _ signature line)
        (let
          [struct? : bool
            (match kind
              [(DefStruct) true]
              [(DefEnum) false]
              [_ (return members)])]
          (when (<= line 0) (return members))
          (let
            [n : i64 (string.string-length signature)]
            [cursor : i64 (doc-search-signature-end signature kind)]
            [member-line : i64
              (+ line (doc-newlines-between signature 0 cursor))]
            [start : i64 (doc-decl-next-token signature cursor n)]
            (while (doc-list-start? signature start n)
              (let
                [end : i64 (doc-scan-form-end signature start n)]
                [name : i64 (doc-decl-next-token signature (+ start 1) end)]
                (when
                  (doc-opaque-form? signature start end)
                  (return (__tl_make-array DocPublicMember 0)))
                (when
                  (and
                    (doc-decl-symbol-start? signature name end)
                    (not (and struct? (doc-field-opaque? signature start end))))
                  (+= member-line (doc-newlines-between signature cursor name))
                  (set! cursor name)
                  (__tl_array-push!
                    members
                    (DocPublicMember
                      (string.substring
                        signature
                        name
                        (- (lexer.scan-symbol-end signature name end) name))
                      member-line)))
                (set! start (doc-decl-next-token signature end n))))))])
    members))

;; One step of the public doc scan (SPEC.md section 2.2). Doc lines carry
;; their text without the marker and one following space. A top-level form is
;; skipped whole, so `;#` and `;:` lines inside it are ordinary comments.
(defenum DocScanKind
  (Blank)
  (ModuleDoc String)
  (ItemDoc String)
  (Comment)
  (Form i64 i64)
  (Other))

;; What the step at a source offset found, and where the next step starts.
(defstruct DocScanStep
  (kind DocScanKind)
  (next i64))

(define (doc-scan-step [src : (& src str)] [start : i64])
  (:cold) : DocScanStep
  (let
    [n : i64 (string.string-length src)]
    [line-end : i64 (source_text.line-end src start)]
    [line-start : i64 (doc-first-nonspace src start line-end)]
    [next-line : i64 (source_text.next-line-start src line-end)]
    (cond
      [(= line-start line-end) (DocScanStep Blank next-line)]
      [(string.is-string-prefix-at src ";#" line-start)
        (DocScanStep
          (ModuleDoc (doc-comment-body src line-start line-end 2))
          next-line)]
      [(string.is-string-prefix-at src ";:" line-start)
        (DocScanStep
          (ItemDoc (doc-comment-body src line-start line-end 2))
          next-line)]
      [(= (string.string-ref src line-start) ';')
        (DocScanStep Comment next-line)]
      [(= (string.string-ref src line-start) '(')
        (let
          [form-end : i64 (doc-scan-form-end src line-start n)]
          [rest-end : i64 (source_text.line-end src form-end)]
          [rest : i64 (doc-first-nonspace src form-end rest-end)]
          ;; A comment after the form on its last line is trailing, never a
          ;; doc line.
          (DocScanStep
            (Form line-start form-end)
            (if (and (< rest rest-end) (= (string.string-ref src rest) ';'))
              (source_text.next-line-start src rest-end)
              form-end)))]
      [else (DocScanStep Other next-line)])))

(define (doc-extract-source [src : String])
  (:cold) : DocExtraction
  (let
    [n : i64 (string.string-length src)]
    [i : i64 0]
    [module-doc : String ""]
    [module-has : bool false]
    [pending-doc : String ""]
    [pending-has : bool false]
    [items : (__tl_dyn-array DocItem) (__tl_make-array DocItem 0)]
    [published : DocPublishedDecls (doc-published-decls)]
    [line : i64 1]
    [line-pos : i64 0]
    (while (< i n)
      (let
        [step : DocScanStep (doc-scan-step src i)]
        [next : i64 step.next]
        (match step.kind
          [(Blank) unit]
          [(ModuleDoc body)
            (set! module-doc (doc-append-line module-doc module-has body))
            (set! module-has true)
            (set! pending-doc "")
            (set! pending-has false)]
          [(ItemDoc body)
            (set! pending-doc (doc-append-line pending-doc pending-has body))
            (set! pending-has true)]
          [(Form line-start form-end)
            (let
              [signature : String
                (string.substring src line-start (- form-end line-start))]
              (if pending-has
                (match (doc-decl-info signature)
                  [(DocDeclInfo kind name)
                    (when
                      (doc-publish-decl! (&mut published) (& kind) (& name))
                      (+= line (doc-newlines-between src line-pos line-start))
                      (set! line-pos line-start)
                      (__tl_array-push!
                        items
                        (Item
                          kind
                          name
                          (unsafe
                            (ptr-read (ptr-addr-of pending-doc)))
                          signature
                          line)))]
                  [(No) unit])
                unit)
              (set! pending-doc "")
              (set! pending-has false))]
          [_
            (set! pending-doc "")
            (set! pending-has false)])
        (set! i next)))
    (Extraction module-doc (doc-item-array-to-list items))))

(defenum ResultDocText
  (:must-use)
  (Ok String)
  (Err String))

(define (doc-read-text [path : (& str)]) : ResultDocText
  (match (io.try-read-file path)
    [(OkIoBytes contents) (Ok (byte_buf.to-string contents))]
    [(ErrIoBytes error)
      (unless (events.machine?) (cli_option.cli-tool-panic-read error))
      (Err
        (cdiag.compiler-diagnostic-tool-message
          (ToolRead)
          (str_cat.str-cat
            "doc: cannot read '"
            (string.copy path)
            "': "
            (io.error-message error)
            "\n")))]))

(defenum ResultDocExtraction
  (:must-use)
  (Ok DocExtraction)
  (Err String))

(define (doc-extract-file [path : (& str)])
  (:cold) : ResultDocExtraction
  (Ok (doc-extract-source (try (doc-read-text path)))))