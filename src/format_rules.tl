;; format_rules.tl - TypeLisp-aware formatter rules.
;;
;; The CST (`format_cst.tl`) stays syntax-neutral. This module adds deterministic
;; gofmt-like rules for common TypeLisp special forms and renders them directly
;; from the CST. `tests/format_golden/` and `format-rules-self-test` pin the
;; output.
(import stdlib.iterator)
(import stdlib.str_cat_runtime as str_cat)
(import format_tokens as tokens)
(import format_cst as cst)
(import format_render_buf as fmt_buf)
(import stdlib.string)

(defstruct FormatLayout
  (emit bool)
  (width i64)
  (flat bool)
  (limit i64))

(defenum ResultFormatString
  (:must-use)
  (Ok String)
  (Err tokens.FormatSourceError))

(define (format-rules-node-colon? [node : (& node cst.FormatCst)])
  (:cold) : bool
  (match node
    [(Atom (Colon)) true]
    [_ false]))

(define (format-rules-node-symbol-name [node : (& node cst.FormatCst)])
  (:cold) : String
  (match node
    [(Atom tok)
      (match tok
        [(Symbol name) (string.copy name)]
        [_ ""])]
    [_ ""]))

(define (format-rules-node-comment? [node : (& node cst.FormatCst)])
  (:cold) : bool
  (match node
    [(Comment _ _) true]
    [_ false]))

(define (format-rules-node-colon-list? [node : (& node cst.FormatCst)])
  (:cold) : bool
  (match node
    [(List items)
      (match (cst.fmt-cst-list-view items)
        [(slice head & _) (format-rules-node-colon? head)]
        [_ false])]
    [_ false]))

(define (format-rules-node-spmd-callable? [node : (& node cst.FormatCst)])
  (:cold) : bool
  (match node
    [(List items)
      (match (cst.fmt-cst-list-view items)
        [(slice colon & rest)
          (and
            (format-rules-node-colon? colon)
            (match rest
              [(slice key & _)
                (string.eq (format-rules-node-symbol-name key) "spmd-callable")]
              [_ false]))]
        [_ false])]
    [_ false]))

(define (format-rules-define-value-rest?
  [rest : (& rest (Slice cst.FormatCst))])
  (:cold) : bool
  (match rest
    [(slice target & _)
      (match target
        [(List _) false]
        [_ true])]
    [_ false]))

(define (format-rules-cfg-top-form-family
  [rest : (& rest (Slice cst.FormatCst))])
  (:cold) : String
  (match rest
    [(slice _ & after-predicate)
      (match after-predicate
        [(slice inner & _) (format-rules-top-form-family inner)]
        [_ ""])]
    [_ ""]))

(define (format-rules-top-form-family-list
  [items : (& items (Slice cst.FormatCst))])
  (:cold) : String
  (match items
    [(slice head & rest)
      (let
        [head-name : String (format-rules-node-symbol-name head)]
        (cond
          [(string.eq head-name "import") "import"]
          [(string.eq head-name "extern") "extern"]
          [(string.eq head-name "include-str") "include-str"]
          [(string.eq head-name "define")
            (if (format-rules-define-value-rest? rest)
              "define"
              "")]
          [(string.eq head-name "cfg") (format-rules-cfg-top-form-family rest)]
          [else ""]))]
    [_ ""]))

(define (format-rules-top-form-family [node : (& node cst.FormatCst)])
  (:cold) : String
  (match node
    [(List items)
      (format-rules-top-form-family-list (cst.fmt-cst-list-view items))]
    [_ ""]))

(define (format-rules-bracket-bindings?
  [items : (& items (Slice cst.FormatCst))])
  (:cold) : bool
  (let
    [seen : bool false]
    (for [node items]
      (match node
        [(Comment _ _) unit]
        [(BracketList _) (set! seen true)]
        [_ (return false)]))
    seen))

;; Direct CST layout interpreter for the normal `fmt`/LSP path. `emit=false`
;; computes the flat width of a fragment, capped at `limit`; `emit=true` writes
;; its bytes. Keeping both modes in one set of rule walkers keeps the grouping
;; decisions in one place without allocating per-form document trees.
(define (format-rules-layout-text
  [text : (& str)]
  [layout : FormatLayout]
  [indent : i64]
  [col : i64]
  [buf : (&mut buf fmt_buf.FmtRenderBuf)])
  (:cold) : i64
  (if layout.emit
    (let
      [text-width : i64 (string.string-length text)]
      (when
        buf.line-comment
        (when (string.eq text " ") (return col))
        (fmt_buf.render-newline-into! buf indent)
        (set! col indent))
      (fmt_buf.fmt-render-buf-append buf text)
      (+ col text-width))
    (if (> col layout.limit)
      col
      (+ col (string.string-length text)))))

(define (format-rules-layout-soft-line
  [layout : FormatLayout]
  [indent : i64]
  [col : i64]
  [buf : (&mut buf fmt_buf.FmtRenderBuf)])
  (:cold) : i64
  (if layout.emit
    (if (and layout.flat (not buf.line-comment))
      (begin
        (fmt_buf.fmt-render-buf-append buf " ")
        (+ col 1))
      (begin
        (fmt_buf.render-newline-into! buf indent)
        indent))
    (if (> col layout.limit)
      col
      (+ col 1))))

(define (format-rules-layout-hard-line
  [layout : FormatLayout]
  [indent : i64]
  [col : i64]
  [buf : (&mut buf fmt_buf.FmtRenderBuf)])
  (:cold) : i64
  (if layout.emit
    (begin
      (fmt_buf.render-newline-into! buf indent)
      indent)
    (if (> col layout.limit)
      col
      (+ col 1000000))))

(define (format-rules-layout-token
  [tok : (& tokens.FormatToken)]
  [layout : FormatLayout]
  [indent : i64]
  [col : i64]
  [buf : (&mut fmt_buf.FmtRenderBuf)])
  (:cold) : i64
  (match tok
    [(or (Int text) (Symbol text) (String text) (Char text) (Comment text))
      (format-rules-layout-text text layout indent col buf)]
    [_
      (format-rules-layout-text
        (& (tokens.format-token-fixed-text tok))
        layout
        indent
        col
        buf)]))

(define (format-rules-layout-cst
  [node : (& node cst.FormatCst)]
  [layout : FormatLayout]
  [indent : i64]
  [col : i64]
  [buf : (&mut buf fmt_buf.FmtRenderBuf)])
  (:cold) : i64
  (match node
    [(Atom tok) (format-rules-layout-token tok layout indent col buf)]
    [(Comment text trailing)
      (if layout.emit
        (fmt_buf.render-comment-into! buf text trailing indent col)
        (format-rules-layout-hard-line
          (FormatLayout false layout.width layout.flat layout.limit)
          indent
          col
          buf))]
    [(Prefix tok child)
      (format-rules-layout-cst
        child
        layout
        indent
        (format-rules-layout-token tok layout indent col buf)
        buf)]
    [(Projection child field)
      (format-rules-layout-text
        field
        layout
        indent
        (format-rules-layout-text
          "."
          layout
          indent
          (format-rules-layout-cst child layout indent col buf)
          buf)
        buf)]
    [(List items)
      (format-rules-layout-list
        (cst.fmt-cst-list-view items)
        layout
        indent
        col
        buf)]
    [(BracketList items)
      (format-rules-layout-delimited
        "["
        (cst.fmt-cst-list-view items)
        "]"
        layout
        indent
        col
        buf)]
    [(Forms items)
      (format-rules-layout-forms
        (cst.fmt-cst-list-view items)
        layout
        indent
        col
        buf)]))

(define (format-rules-layout-space-cst
  [node : (& node cst.FormatCst)]
  [layout : FormatLayout]
  [indent : i64]
  [col : i64]
  [buf : (&mut buf fmt_buf.FmtRenderBuf)])
  (:cold) : i64
  (format-rules-layout-cst
    node
    layout
    indent
    (format-rules-layout-text " " layout indent col buf)
    buf))

(define (format-rules-layout-colon-pair
  [colon : (& cst.FormatCst)]
  [next : (& cst.FormatCst)]
  [layout : FormatLayout]
  [indent : i64]
  [col : i64]
  [buf : (&mut buf fmt_buf.FmtRenderBuf)])
  (:cold) : i64
  (format-rules-layout-space-cst
    next
    layout
    indent
    (format-rules-layout-cst colon layout indent col buf)
    buf))

(define (format-rules-layout-return-type-tail
  [colon : (& cst.FormatCst)]
  [typ : (& cst.FormatCst)]
  [layout : FormatLayout]
  [indent : i64]
  [col : i64]
  [buf : (&mut buf fmt_buf.FmtRenderBuf)])
  (:cold) : i64
  (format-rules-layout-colon-pair
    colon
    typ
    layout
    indent
    (format-rules-layout-text " " layout indent col buf)
    buf))

(define (format-rules-layout-return-type-breakable-tail-inner
  [colon : (& cst.FormatCst)]
  [typ : (& cst.FormatCst)]
  [layout : FormatLayout]
  [indent : i64]
  [col : i64]
  [buf : (&mut buf fmt_buf.FmtRenderBuf)])
  (:cold) : i64
  (format-rules-layout-colon-pair
    colon
    typ
    layout
    indent
    (format-rules-layout-soft-line layout indent col buf)
    buf))

(define (format-rules-layout-return-type-breakable-tail
  [colon : (& cst.FormatCst)]
  [typ : (& cst.FormatCst)]
  [layout : FormatLayout]
  [indent : i64]
  [col : i64]
  [buf : (&mut buf fmt_buf.FmtRenderBuf)])
  (:cold) : i64
  (if layout.emit
    (let
      [remaining : i64 (- layout.width col)]
      [flat-width : i64
        (format-rules-layout-return-type-breakable-tail-inner
          colon
          typ
          (FormatLayout false layout.width false remaining)
          indent
          0
          buf)]
      (format-rules-layout-return-type-breakable-tail-inner
        colon
        typ
        (FormatLayout true layout.width (<= flat-width remaining) layout.limit)
        indent
        col
        buf))
    (format-rules-layout-return-type-breakable-tail-inner
      colon
      typ
      (FormatLayout false layout.width layout.flat layout.limit)
      indent
      col
      buf)))

(define (format-rules-layout-metadata-return-type-tail
  [spmd-callable? : bool]
  [colon : (& cst.FormatCst)]
  [typ : (& cst.FormatCst)]
  [layout : FormatLayout]
  [indent : i64]
  [col : i64]
  [buf : (&mut buf fmt_buf.FmtRenderBuf)])
  (:cold) : i64
  (if spmd-callable?
    (format-rules-layout-colon-pair
      colon
      typ
      layout
      indent
      (format-rules-layout-hard-line layout indent col buf)
      buf)
    (format-rules-layout-return-type-breakable-tail
      colon
      typ
      layout
      indent
      col
      buf)))

(define (format-rules-layout-inline-tail
  [slots : (& slots (Slice cst.FormatCst))]
  [layout : FormatLayout]
  [indent : i64]
  [col : i64]
  [buf : (&mut buf fmt_buf.FmtRenderBuf)])
  (:cold) : i64
  (let
    [end : i64 (length slots)]
    [out : i64 col]
    (for [index (iterator.range 0 end)]
      (set!
        out
        (format-rules-layout-space-cst
          (& (array-ref slots index))
          layout
          indent
          out
          buf)))
    out))

(define (format-rules-layout-hard-tail
  [slots : (& slots (Slice cst.FormatCst))]
  [arms : bool]
  [or-arms : bool]
  [layout : FormatLayout]
  [indent : i64]
  [col : i64]
  [buf : (&mut buf fmt_buf.FmtRenderBuf)])
  (:cold) : i64
  (let
    [index : i64 0]
    [end : i64 (length slots)]
    [out : i64 col]
    [last-comment : bool false]
    (while (< index end)
      (let
        [node : (& slots cst.FormatCst) (& (array-ref slots index))]
        [after-line : i64 (format-rules-layout-hard-line layout indent out buf)]
        (if (if (format-rules-node-colon? node)
          (< (+ index 1) end)
          false)
          (let
            [next : (& slots cst.FormatCst) (& (array-ref slots (+ index 1)))]
            (if (format-rules-node-comment? next)
              (begin
                (set!
                  out
                  (format-rules-layout-cst node layout indent after-line buf))
                (set! last-comment false)
                (+= index 1))
              (begin
                (set!
                  out
                  (format-rules-layout-colon-pair
                    node
                    next
                    layout
                    indent
                    after-line
                    buf))
                (set! last-comment (format-rules-node-comment? next))
                (+= index 2))))
          (begin
            (set!
              out
              (if arms
                (format-rules-layout-arm-cst
                  node
                  or-arms
                  layout
                  indent
                  after-line
                  buf)
                (format-rules-layout-cst node layout indent after-line buf)))
            (set! last-comment (format-rules-node-comment? node))
            (+= index 1)))))
    (if last-comment
      (format-rules-layout-hard-line layout indent out buf)
      out)))

;; Match and cond arms: a bracket arm with two or more body forms is laid out
;; like a `begin` body, its head on the bracket's line and one form per line.
(define (format-rules-arm-form-count [items : (& items (Slice cst.FormatCst))])
  (:cold) : i64
  (let
    [count : i64 0]
    (for [index (iterator.range 0 (length items))]
      (unless
        (format-rules-node-comment? (& (array-ref items index)))
        (+= count 1)))
    count))

;; A `:` after the head marks a parameter or binding clause such as
;; `[arms : ExprClause ...]` in a `(cond ...)` macro signature, never an arm.
(define (format-rules-arm-sequence? [node : (& node cst.FormatCst)])
  (:cold) : bool
  (match node
    [(BracketList items)
      (match (cst.fmt-cst-list-view items)
        [(slice head & rest)
          (and
            (not (format-rules-node-comment? head))
            (match rest
              [(slice second & _) (not (format-rules-node-colon? second))]
              [(slice) false])
            (> (format-rules-arm-form-count (cst.fmt-cst-list-view items)) 2))]
        [(slice) false])]
    [_ false]))

(define (format-rules-arms-have-sequence?
  [items : (& items (Slice cst.FormatCst))])
  (:cold) : bool
  (let
    [index : i64 0]
    [found : bool false]
    (while (and (not found) (< index (length items)))
      (set! found (format-rules-arm-sequence? (& (array-ref items index))))
      (+= index 1))
    found))

(define (format-rules-layout-arm-cst
  [node : (& node cst.FormatCst)]
  [or-arms : bool]
  [layout : FormatLayout]
  [indent : i64]
  [col : i64]
  [buf : (&mut buf fmt_buf.FmtRenderBuf)])
  (:cold) : i64
  (cond
    [(and or-arms (format-rules-arm-or-pattern? node))
      (format-rules-layout-or-arm node layout indent col buf)]
    [(format-rules-arm-sequence? node)
      (match node
        [(BracketList items)
          (match (cst.fmt-cst-list-view items)
            [(slice head & body)
              (format-rules-layout-text
                "]"
                layout
                indent
                (format-rules-layout-arm-hard-tail
                  false
                  false
                  body
                  layout
                  (+ indent 2)
                  (format-rules-layout-cst
                    head
                    layout
                    indent
                    (format-rules-layout-text "[" layout indent col buf)
                    buf)
                  buf)
                buf)]
            [(slice) col])]
        [_ col])]
    [else (format-rules-layout-cst node layout indent col buf)]))

(define (format-rules-layout-arm-hard-tail
  [arms : bool]
  [or-arms : bool]
  [items : (& items (Slice cst.FormatCst))]
  [layout : FormatLayout]
  [indent : i64]
  [col : i64]
  [buf : (&mut buf fmt_buf.FmtRenderBuf)])
  (:cold) : i64
  (format-rules-layout-hard-tail items arms or-arms layout indent col buf))

;; `(head first arm...)` for match, or `(head arm...)` for a cond that has a
;; multi-form arm, with every arm on its own line. A match arm whose pattern
;; is `(or ...)` fills its alternatives (`format-rules-layout-or-arm`).
(define (format-rules-layout-arms-form
  [head : (& str)]
  [rest : (& rest (Slice cst.FormatCst))]
  [skip-first : bool]
  [layout : FormatLayout]
  [indent : i64]
  [col : i64]
  [buf : (&mut buf fmt_buf.FmtRenderBuf)])
  (:cold) : i64
  (let
    [after-head : i64
      (format-rules-layout-text
        head
        layout
        indent
        (format-rules-layout-text "(" layout indent col buf)
        buf)]
    (format-rules-layout-text
      ")"
      layout
      indent
      (match rest
        [(slice first & arms)
          (if skip-first
            (format-rules-layout-arm-hard-tail
              true
              true
              arms
              layout
              (+ indent 2)
              (format-rules-layout-space-cst first layout indent after-head buf)
              buf)
            (format-rules-layout-arm-hard-tail
              true
              false
              rest
              layout
              (+ indent 2)
              after-head
              buf))]
        [(slice) after-head])
      buf)))

(define (format-rules-layout-tail-separator
  [previous-comment : bool]
  [node : (& node cst.FormatCst)]
  [layout : FormatLayout]
  [indent : i64]
  [col : i64]
  [buf : (&mut buf fmt_buf.FmtRenderBuf)])
  (:cold) : i64
  (if (or previous-comment (format-rules-node-comment? node))
    (format-rules-layout-hard-line layout indent col buf)
    (format-rules-layout-soft-line layout indent col buf)))

(define (format-rules-layout-list-tail-dense
  [previous-comment : bool]
  [slots : (& slots (Slice cst.FormatCst))]
  [layout : FormatLayout]
  [indent : i64]
  [col : i64]
  [buf : (&mut buf fmt_buf.FmtRenderBuf)])
  (:cold) : i64
  (let
    [index : i64 0]
    [end : i64 (length slots)]
    [out : i64 col]
    [prev-comment : bool previous-comment]
    [last-comment : bool false]
    (while (< index end)
      (let
        [node : (& slots cst.FormatCst) (& (array-ref slots index))]
        [after-separator : i64
          (format-rules-layout-tail-separator
            prev-comment
            node
            layout
            indent
            out
            buf)]
        (if (if (format-rules-node-colon? node)
          (< (+ index 1) end)
          false)
          (let
            [next : (& slots cst.FormatCst) (& (array-ref slots (+ index 1)))]
            (if (format-rules-node-comment? next)
              (begin
                (set!
                  out
                  (format-rules-layout-cst
                    node
                    layout
                    indent
                    after-separator
                    buf))
                (set! prev-comment false)
                (set! last-comment false)
                (+= index 1))
              (begin
                (set!
                  out
                  (format-rules-layout-colon-pair
                    node
                    next
                    layout
                    indent
                    after-separator
                    buf))
                (set! prev-comment (format-rules-node-comment? next))
                (set! last-comment (format-rules-node-comment? next))
                (+= index 2))))
          (begin
            (set!
              out
              (format-rules-layout-cst node layout indent after-separator buf))
            (set! prev-comment (format-rules-node-comment? node))
            (set! last-comment prev-comment)
            (+= index 1)))))
    (if last-comment
      (format-rules-layout-hard-line layout indent out buf)
      out)))

(define (format-rules-layout-list-items
  [slots : (& slots (Slice cst.FormatCst))]
  [layout : FormatLayout]
  [indent : i64]
  [col : i64]
  [buf : (&mut buf fmt_buf.FmtRenderBuf)])
  (:cold) : i64
  (if (= (length slots) 0)
    col
    (let
      [first : (& slots cst.FormatCst) (& (array-ref slots 0))]
      [after-first : i64 (format-rules-layout-cst first layout indent col buf)]
      (if (<= (length slots) 1)
        (if (format-rules-node-comment? first)
          (format-rules-layout-hard-line layout indent after-first buf)
          after-first)
        (format-rules-layout-list-tail-dense
          (format-rules-node-comment? first)
          (slice-view slots 1 (- (length slots) 1))
          layout
          indent
          after-first
          buf)))))

(define (format-rules-layout-delimited-inner
  [open : (& str)]
  [items : (& items (Slice cst.FormatCst))]
  [close : (& str)]
  [layout : FormatLayout]
  [indent : i64]
  [col : i64]
  [buf : (&mut buf fmt_buf.FmtRenderBuf)])
  (:cold) : i64
  (format-rules-layout-text
    close
    layout
    indent
    (format-rules-layout-list-items
      items
      layout
      (+ indent 2)
      (format-rules-layout-text open layout indent col buf)
      buf)
    buf))

(define (format-rules-layout-delimited
  [open : (& str)]
  [items : (& items (Slice cst.FormatCst))]
  [close : (& str)]
  [layout : FormatLayout]
  [indent : i64]
  [col : i64]
  [buf : (&mut buf fmt_buf.FmtRenderBuf)])
  (:cold) : i64
  (if layout.emit
    (let
      [remaining : i64 (- layout.width col)]
      [flat-width : i64
        (format-rules-layout-delimited-inner
          open
          items
          close
          (FormatLayout false layout.width false remaining)
          indent
          0
          buf)]
      (format-rules-layout-delimited-inner
        open
        items
        close
        (FormatLayout true layout.width (<= flat-width remaining) layout.limit)
        indent
        col
        buf))
    (format-rules-layout-delimited-inner
      open
      items
      close
      (FormatLayout false layout.width layout.flat layout.limit)
      indent
      col
      buf)))

(define (format-rules-layout-inline-form-inner
  [head : (& str)]
  [rest : (& rest (Slice cst.FormatCst))]
  [layout : FormatLayout]
  [indent : i64]
  [col : i64]
  [buf : (&mut buf fmt_buf.FmtRenderBuf)])
  (:cold) : i64
  (format-rules-layout-text
    ")"
    layout
    indent
    (format-rules-layout-inline-tail
      rest
      layout
      indent
      (format-rules-layout-text
        head
        layout
        indent
        (format-rules-layout-text "(" layout indent col buf)
        buf)
      buf)
    buf))

(define (format-rules-layout-inline-form
  [head : (& str)]
  [rest : (& rest (Slice cst.FormatCst))]
  [layout : FormatLayout]
  [indent : i64]
  [col : i64]
  [buf : (&mut buf fmt_buf.FmtRenderBuf)])
  (:cold) : i64
  (if layout.emit
    (let
      [remaining : i64 (- layout.width col)]
      [flat-width : i64
        (format-rules-layout-inline-form-inner
          head
          rest
          (FormatLayout false layout.width false remaining)
          indent
          0
          buf)]
      (format-rules-layout-inline-form-inner
        head
        rest
        (FormatLayout true layout.width (<= flat-width remaining) layout.limit)
        indent
        col
        buf))
    (format-rules-layout-inline-form-inner
      head
      rest
      (FormatLayout false layout.width layout.flat layout.limit)
      indent
      col
      buf)))

(define (format-rules-layout-line-form
  [head : (& str)]
  [rest : (& rest (Slice cst.FormatCst))]
  [layout : FormatLayout]
  [indent : i64]
  [col : i64]
  [buf : (&mut buf fmt_buf.FmtRenderBuf)])
  (:cold) : i64
  (format-rules-layout-text
    ")"
    layout
    indent
    (format-rules-layout-hard-tail
      rest
      false
      false
      layout
      (+ indent 2)
      (format-rules-layout-text
        head
        layout
        indent
        (format-rules-layout-text "(" layout indent col buf)
        buf)
      buf)
    buf))

(define (format-rules-layout-first-line-form
  [head : (& str)]
  [first : (& cst.FormatCst)]
  [rest : (& rest (Slice cst.FormatCst))]
  [layout : FormatLayout]
  [indent : i64]
  [col : i64]
  [buf : (&mut buf fmt_buf.FmtRenderBuf)])
  (:cold) : i64
  (format-rules-layout-text
    ")"
    layout
    indent
    (format-rules-layout-hard-tail
      rest
      false
      false
      layout
      (+ indent 2)
      (format-rules-layout-space-cst
        first
        layout
        indent
        (format-rules-layout-text
          head
          layout
          indent
          (format-rules-layout-text "(" layout indent col buf)
          buf)
        buf)
      buf)
    buf))

(define (format-rules-layout-first-or-line-form
  [head : (& str)]
  [rest : (& rest (Slice cst.FormatCst))]
  [layout : FormatLayout]
  [indent : i64]
  [col : i64]
  [buf : (&mut buf fmt_buf.FmtRenderBuf)])
  (:cold) : i64
  (match rest
    [(slice) (format-rules-layout-inline-form head rest layout indent col buf)]
    [(slice first & tail)
      (format-rules-layout-first-line-form
        head
        first
        tail
        layout
        indent
        col
        buf)]))

(define (format-rules-layout-let-binding-annotated-inner
  [name : (& cst.FormatCst)]
  [colon : (& cst.FormatCst)]
  [typ : (& cst.FormatCst)]
  [init : (& cst.FormatCst)]
  [layout : FormatLayout]
  [indent : i64]
  [col : i64]
  [buf : (&mut buf fmt_buf.FmtRenderBuf)])
  (:cold) : i64
  (format-rules-layout-text
    "]"
    layout
    indent
    (format-rules-layout-cst
      init
      layout
      (+ indent 2)
      (format-rules-layout-soft-line
        layout
        (+ indent 2)
        (format-rules-layout-space-cst
          typ
          layout
          indent
          (format-rules-layout-space-cst
            colon
            layout
            indent
            (format-rules-layout-cst
              name
              layout
              indent
              (format-rules-layout-text "[" layout indent col buf)
              buf)
            buf)
          buf)
        buf)
      buf)
    buf))

(define (format-rules-layout-let-binding-annotated
  [name : (& cst.FormatCst)]
  [colon : (& cst.FormatCst)]
  [typ : (& cst.FormatCst)]
  [init : (& cst.FormatCst)]
  [layout : FormatLayout]
  [indent : i64]
  [col : i64]
  [buf : (&mut buf fmt_buf.FmtRenderBuf)])
  (:cold) : i64
  (if layout.emit
    (let
      [remaining : i64 (- layout.width col)]
      [flat-width : i64
        (format-rules-layout-let-binding-annotated-inner
          name
          colon
          typ
          init
          (FormatLayout false layout.width false remaining)
          indent
          0
          buf)]
      (format-rules-layout-let-binding-annotated-inner
        name
        colon
        typ
        init
        (FormatLayout true layout.width (<= flat-width remaining) layout.limit)
        indent
        col
        buf))
    (format-rules-layout-let-binding-annotated-inner
      name
      colon
      typ
      init
      (FormatLayout false layout.width layout.flat layout.limit)
      indent
      col
      buf)))

(define (format-rules-layout-let-binding-unannotated-inner
  [name : (& cst.FormatCst)]
  [init : (& cst.FormatCst)]
  [layout : FormatLayout]
  [indent : i64]
  [col : i64]
  [buf : (&mut buf fmt_buf.FmtRenderBuf)])
  (:cold) : i64
  (format-rules-layout-text
    "]"
    layout
    indent
    (format-rules-layout-cst
      init
      layout
      (+ indent 2)
      (format-rules-layout-soft-line
        layout
        (+ indent 2)
        (format-rules-layout-cst
          name
          layout
          indent
          (format-rules-layout-text "[" layout indent col buf)
          buf)
        buf)
      buf)
    buf))

(define (format-rules-layout-let-binding-unannotated
  [name : (& cst.FormatCst)]
  [init : (& cst.FormatCst)]
  [layout : FormatLayout]
  [indent : i64]
  [col : i64]
  [buf : (&mut buf fmt_buf.FmtRenderBuf)])
  (:cold) : i64
  (if layout.emit
    (let
      [remaining : i64 (- layout.width col)]
      [flat-width : i64
        (format-rules-layout-let-binding-unannotated-inner
          name
          init
          (FormatLayout false layout.width false remaining)
          indent
          0
          buf)]
      (format-rules-layout-let-binding-unannotated-inner
        name
        init
        (FormatLayout true layout.width (<= flat-width remaining) layout.limit)
        indent
        col
        buf))
    (format-rules-layout-let-binding-unannotated-inner
      name
      init
      (FormatLayout false layout.width layout.flat layout.limit)
      indent
      col
      buf)))

(define (format-rules-layout-let-item-list
  [items : (& items (Slice cst.FormatCst))]
  [layout : FormatLayout]
  [indent : i64]
  [col : i64]
  [buf : (&mut buf fmt_buf.FmtRenderBuf)])
  (:cold) : i64
  (match items
    [(slice name & after-name)
      (match after-name
        [(slice second & after-second)
          (match after-second
            [(slice)
              (format-rules-layout-let-binding-unannotated
                name
                second
                layout
                indent
                col
                buf)]
            [(slice typ & after-typ)
              (match after-typ
                [(slice init & after-init)
                  (if (= (length after-init) 0)
                    (if (format-rules-node-colon? (& second))
                      (format-rules-layout-let-binding-annotated
                        name
                        second
                        typ
                        init
                        layout
                        indent
                        col
                        buf)
                      (format-rules-layout-delimited
                        "["
                        items
                        "]"
                        layout
                        indent
                        col
                        buf))
                    (format-rules-layout-delimited
                      "["
                      items
                      "]"
                      layout
                      indent
                      col
                      buf))]
                [_
                  (format-rules-layout-delimited
                    "["
                    items
                    "]"
                    layout
                    indent
                    col
                    buf)])]
            [_
              (format-rules-layout-delimited
                "["
                items
                "]"
                layout
                indent
                col
                buf)])]
        [_ (format-rules-layout-delimited "[" items "]" layout indent col buf)])]
    [_ (format-rules-layout-delimited "[" items "]" layout indent col buf)]))

(define (format-rules-layout-let-item
  [node : (& node cst.FormatCst)]
  [layout : FormatLayout]
  [indent : i64]
  [col : i64]
  [buf : (&mut buf fmt_buf.FmtRenderBuf)])
  (:cold) : i64
  (match node
    [(BracketList items)
      (format-rules-layout-let-item-list
        (cst.fmt-cst-list-view items)
        layout
        indent
        col
        buf)]
    [_ (format-rules-layout-cst node layout indent col buf)]))

(defstruct FormatLetTail
  (col i64)
  (last-comment bool))

(define (format-rules-layout-let-items
  [items : (& items (Slice cst.FormatCst))]
  [layout : FormatLayout]
  [indent : i64]
  [state : FormatLetTail]
  [buf : (&mut fmt_buf.FmtRenderBuf)])
  (:cold) : FormatLetTail
  (for [index (iterator.range 0 (length items))]
    (let
      [node : (& items cst.FormatCst) (& (array-ref items index))]
      [col : i64 (format-rules-layout-hard-line layout indent state.col buf)]
      (set!
        state
        (match node
          [(Comment text trailing)
            (FormatLetTail
              (if layout.emit
                (fmt_buf.render-comment-into!
                  buf
                  text
                  (and trailing (not state.last-comment))
                  indent
                  col)
                (format-rules-layout-hard-line layout indent col buf))
              true)]
          [_
            (FormatLetTail
              (format-rules-layout-let-item node layout indent col buf)
              false)]))))
  state)

(define (format-rules-layout-let
  [rest : (& rest (Slice cst.FormatCst))]
  [layout : FormatLayout]
  [indent : i64]
  [col : i64]
  [buf : (&mut fmt_buf.FmtRenderBuf)])
  (:cold) : i64
  (let
    [start : FormatLetTail
      (FormatLetTail
        (format-rules-layout-text
          "let"
          layout
          indent
          (format-rules-layout-text "(" layout indent col buf)
          buf)
        false)]
    [body-indent : i64 (+ indent 2)]
    [tail : FormatLetTail
      (match rest
        [(slice (List boxed) & body)
          (let
            [bindings : (& rest (Slice cst.FormatCst))
              (cst.fmt-cst-list-view boxed)]
            (cond
              [(= (length bindings) 0)
                (format-rules-layout-let-items
                  body
                  layout
                  body-indent
                  (FormatLetTail
                    (format-rules-layout-text
                      "[]"
                      layout
                      body-indent
                      (format-rules-layout-hard-line
                        layout
                        body-indent
                        start.col
                        buf)
                      buf)
                    false)
                  buf)]
              [(format-rules-bracket-bindings? bindings)
                (format-rules-layout-let-items
                  body
                  layout
                  body-indent
                  (format-rules-layout-let-items
                    bindings
                    layout
                    body-indent
                    start
                    buf)
                  buf)]
              [else
                (format-rules-layout-let-items
                  rest
                  layout
                  body-indent
                  start
                  buf)]))]
        [_ (format-rules-layout-let-items rest layout body-indent start buf)])]
    (format-rules-layout-text
      ")"
      layout
      indent
      (if tail.last-comment
        (format-rules-layout-hard-line layout body-indent tail.col buf)
        tail.col)
      buf)))

(define (format-rules-layout-signature-annotated
  [head : (& str)]
  [target : (& cst.FormatCst)]
  [colon : (& cst.FormatCst)]
  [typ : (& cst.FormatCst)]
  [body-items : (& (Slice cst.FormatCst))]
  [layout : FormatLayout]
  [indent : i64]
  [col : i64]
  [buf : (&mut buf fmt_buf.FmtRenderBuf)])
  (:cold) : i64
  (format-rules-layout-text
    ")"
    layout
    indent
    (format-rules-layout-hard-tail
      body-items
      false
      false
      layout
      (+ indent 2)
      (format-rules-layout-return-type-tail
        colon
        typ
        layout
        (+ indent 2)
        (format-rules-layout-space-cst
          target
          layout
          indent
          (format-rules-layout-text
            head
            layout
            indent
            (format-rules-layout-text "(" layout indent col buf)
            buf)
          buf)
        buf)
      buf)
    buf))

(define (format-rules-layout-define-metadata-tail
  [metadata : (& cst.FormatCst)]
  [rest : (& rest (Slice cst.FormatCst))]
  [layout : FormatLayout]
  [indent : i64]
  [col : i64]
  [buf : (&mut buf fmt_buf.FmtRenderBuf)])
  (:cold) : i64
  (let
    [spmd-callable? : bool (format-rules-node-spmd-callable? (& metadata))]
    [next-col : i64
      (format-rules-layout-cst
        metadata
        layout
        indent
        (format-rules-layout-hard-line layout indent col buf)
        buf)]
    (match rest
      [(slice next & tail)
        (cond
          [(format-rules-node-colon-list? (& next))
            (format-rules-layout-define-metadata-tail
              next
              tail
              layout
              indent
              next-col
              buf)]
          [(format-rules-node-colon? (& next))
            (match tail
              [(slice typ & body)
                (format-rules-layout-hard-tail
                  body
                  false
                  false
                  layout
                  indent
                  (format-rules-layout-metadata-return-type-tail
                    spmd-callable?
                    next
                    typ
                    layout
                    indent
                    next-col
                    buf)
                  buf)]
              [_
                (format-rules-layout-hard-tail
                  rest
                  false
                  false
                  layout
                  indent
                  next-col
                  buf)])]
          [else
            (format-rules-layout-hard-tail
              rest
              false
              false
              layout
              indent
              next-col
              buf)])]
      [_ next-col])))

(define (format-rules-layout-define-metadata
  [target : (& cst.FormatCst)]
  [metadata : (& cst.FormatCst)]
  [rest : (& rest (Slice cst.FormatCst))]
  [layout : FormatLayout]
  [indent : i64]
  [col : i64]
  [buf : (&mut buf fmt_buf.FmtRenderBuf)])
  (:cold) : i64
  (format-rules-layout-text
    ")"
    layout
    indent
    (format-rules-layout-define-metadata-tail
      metadata
      rest
      layout
      (+ indent 2)
      (format-rules-layout-space-cst
        target
        layout
        indent
        (format-rules-layout-text
          "define"
          layout
          indent
          (format-rules-layout-text "(" layout indent col buf)
          buf)
        buf)
      buf)
    buf))

(define (format-rules-layout-define-body
  [target : (& cst.FormatCst)]
  [body-items : (& (Slice cst.FormatCst))]
  [layout : FormatLayout]
  [indent : i64]
  [col : i64]
  [buf : (&mut buf fmt_buf.FmtRenderBuf)])
  (:cold) : i64
  (format-rules-layout-text
    ")"
    layout
    indent
    (format-rules-layout-hard-tail
      body-items
      false
      false
      layout
      (+ indent 2)
      (format-rules-layout-space-cst
        target
        layout
        indent
        (format-rules-layout-text
          "define"
          layout
          indent
          (format-rules-layout-text "(" layout indent col buf)
          buf)
        buf)
      buf)
    buf))

(define (format-rules-layout-define
  [rest : (& rest (Slice cst.FormatCst))]
  [layout : FormatLayout]
  [indent : i64]
  [col : i64]
  [buf : (&mut buf fmt_buf.FmtRenderBuf)])
  (:cold) : i64
  (match rest
    [(slice target & after-target)
      (match after-target
        [(slice second & after-second)
          (if (format-rules-node-colon? (& second))
            (match after-second
              [(slice typ & body)
                (if (= (length body) 0)
                  (format-rules-layout-first-or-line-form
                    "define"
                    rest
                    layout
                    indent
                    col
                    buf)
                  (format-rules-layout-signature-annotated
                    "define"
                    target
                    second
                    typ
                    body
                    layout
                    indent
                    col
                    buf))]
              [_
                (format-rules-layout-first-or-line-form
                  "define"
                  rest
                  layout
                  indent
                  col
                  buf)])
            (if (format-rules-node-colon-list? (& second))
              (format-rules-layout-define-metadata
                target
                second
                after-second
                layout
                indent
                col
                buf)
              (format-rules-layout-define-body
                target
                after-target
                layout
                indent
                col
                buf)))]
        [_
          (format-rules-layout-first-or-line-form
            "define"
            rest
            layout
            indent
            col
            buf)])]
    [_
      (format-rules-layout-first-or-line-form
        "define"
        rest
        layout
        indent
        col
        buf)]))

(define (format-rules-layout-callable
  [head : (& str)]
  [rest : (& (Slice cst.FormatCst))]
  [layout : FormatLayout]
  [indent : i64]
  [col : i64]
  [buf : (&mut fmt_buf.FmtRenderBuf)])
  (:cold) : i64
  (match rest
    [(slice target colon typ & body)
      (when
        (and (format-rules-node-colon? colon) (> (length body) 0))
        (return
          (format-rules-layout-signature-annotated
            head
            target
            colon
            typ
            body
            layout
            indent
            col
            buf)))]
    [_ unit])
  (format-rules-layout-first-or-line-form head rest layout indent col buf))

;; A loop ends with a body expression after its bracketed binding clauses. A
;; signature that only declares bracketed parameters, such as the prelude's own
;; `(defmacro (for [bindings : ExprBindingClause ...] [body : Expr ...]) ...)`,
;; keeps the ordinary call layout. Trailing comments do not decide.
(define (format-rules-loop-form-from?
  [items : (& items (Slice cst.FormatCst))]
  [ends-in-body : bool])
  (:cold) : bool
  (match items
    [(slice) ends-in-body]
    [(slice node & tail)
      (format-rules-loop-form-from?
        tail
        (match node
          [(cst.FormatCst.BracketList _) false]
          [(cst.FormatCst.Comment _ _) ends-in-body]
          [_ true]))]))

(define (format-rules-node-or-list? [node : (& node cst.FormatCst)])
  (:cold) : bool
  (match node
    [(List items)
      (match (cst.fmt-cst-list-view items)
        [(slice head & _) (string.eq (format-rules-node-symbol-name head) "or")]
        [_ false])]
    [_ false]))

;; Whether `node` is a `[pattern body...]` arm whose pattern is `(or ...)`.
(define (format-rules-arm-or-pattern? [node : (& node cst.FormatCst)])
  (:cold) : bool
  (match node
    [(BracketList items)
      (match (cst.fmt-cst-list-view items)
        [(slice pattern & _) (format-rules-node-or-list? pattern)]
        [_ false])]
    [_ false]))

;; A match arm with an `(or ...)` pattern is delimited like any arm, but the
;; pattern fills its alternatives. The emitting pass first measures whether
;; the whole arm fits flat on its line.
(define (format-rules-layout-or-arm
  [node : (& node cst.FormatCst)]
  [layout : FormatLayout]
  [indent : i64]
  [col : i64]
  [buf : (&mut buf fmt_buf.FmtRenderBuf)])
  (:cold) : i64
  (match node
    [(BracketList items)
      (if layout.emit
        (let
          [remaining : i64 (- layout.width col)]
          [flat-width : i64
            (format-rules-layout-or-arm-inner
              (cst.fmt-cst-list-view items)
              (FormatLayout false layout.width false remaining)
              indent
              0
              buf)]
          (format-rules-layout-or-arm-inner
            (cst.fmt-cst-list-view items)
            (FormatLayout
              true
              layout.width
              (<= flat-width remaining)
              layout.limit)
            indent
            col
            buf))
        (format-rules-layout-or-arm-inner
          (cst.fmt-cst-list-view items)
          (FormatLayout false layout.width layout.flat layout.limit)
          indent
          col
          buf))]
    [_ (format-rules-layout-cst node layout indent col buf)]))

(define (format-rules-layout-or-arm-inner
  [items : (& items (Slice cst.FormatCst))]
  [layout : FormatLayout]
  [indent : i64]
  [col : i64]
  [buf : (&mut buf fmt_buf.FmtRenderBuf)])
  (:cold) : i64
  (let
    [pattern : (& items cst.FormatCst) (& (array-ref items 0))]
    [after-pattern : i64
      (format-rules-layout-or-fill
        pattern
        layout
        (+ indent 2)
        (format-rules-layout-text "[" layout indent col buf)
        buf)]
    (format-rules-layout-text
      "]"
      layout
      indent
      (cond
        [(<= (length items) 1) after-pattern]
        [(> (format-rules-arm-form-count items) 2)
          (format-rules-layout-hard-tail
            (slice-view items 1 (- (length items) 1))
            false
            false
            layout
            (+ indent 2)
            after-pattern
            buf)]
        [else
          (format-rules-layout-list-tail-dense
            (format-rules-node-comment? pattern)
            (slice-view items 1 (- (length items) 1))
            layout
            (+ indent 2)
            after-pattern
            buf)])
      buf)))

;; An `(or ...)` pattern that does not fit on its line packs as many
;; alternatives per line as fit, each continuation line aligned under the first
;; alternative. A comment between alternatives stays on its own line.
(define (format-rules-layout-or-fill
  [node : (& node cst.FormatCst)]
  [layout : FormatLayout]
  [indent : i64]
  [col : i64]
  [buf : (&mut buf fmt_buf.FmtRenderBuf)])
  (:cold) : i64
  (if (not layout.emit)
    (format-rules-layout-cst
      node
      (FormatLayout false layout.width layout.flat layout.limit)
      indent
      col
      buf)
    (let
      [remaining : i64 (- layout.width col)]
      [flat-width : i64
        (format-rules-layout-cst
          node
          (FormatLayout false layout.width false remaining)
          indent
          0
          buf)]
      (if (<= flat-width remaining)
        (format-rules-layout-cst
          node
          (FormatLayout true layout.width true layout.limit)
          indent
          col
          buf)
        (match node
          [(cst.FormatCst.List boxed)
            (let
              [items : (& node (Slice cst.FormatCst))
                (cst.fmt-cst-list-view boxed)]
              [align : i64 (+ col 4)]
              [end : i64 (length items)]
              [out : i64
                (format-rules-layout-text
                  "(or"
                  (FormatLayout true layout.width layout.flat layout.limit)
                  indent
                  col
                  buf)]
              [first : bool true]
              [break-next : bool false]
              (for [index (iterator.range 1 end)]
                (let
                  [alternative : (& items cst.FormatCst)
                    (& (array-ref items index))]
                  (if (format-rules-node-comment? alternative)
                    (begin
                      (set!
                        out
                        (format-rules-layout-cst
                          alternative
                          (FormatLayout
                            true
                            layout.width
                            layout.flat
                            layout.limit)
                          align
                          (if first
                            (format-rules-layout-text
                              " "
                              (FormatLayout
                                true
                                layout.width
                                layout.flat
                                layout.limit)
                              align
                              out
                              buf)
                            (format-rules-layout-hard-line
                              (FormatLayout
                                true
                                layout.width
                                layout.flat
                                layout.limit)
                              align
                              out
                              buf))
                          buf))
                      (set! break-next true))
                    (let
                      [alternative-width : i64
                        (format-rules-layout-cst
                          alternative
                          (FormatLayout
                            false
                            layout.width
                            false
                            (- layout.width align))
                          align
                          0
                          buf)]
                      ;; The last alternative also needs room for `)`.
                      [needed : i64
                        (+
                          out
                          1
                          alternative-width
                          (if (= index (- end 1))
                            1
                            0))]
                      (set!
                        out
                        (format-rules-layout-cst
                          alternative
                          (FormatLayout
                            true
                            layout.width
                            layout.flat
                            layout.limit)
                          align
                          (if (or
                            break-next
                            (and (not first) (> needed layout.width)))
                            (format-rules-layout-hard-line
                              (FormatLayout
                                true
                                layout.width
                                layout.flat
                                layout.limit)
                              align
                              out
                              buf)
                            (format-rules-layout-text
                              " "
                              (FormatLayout
                                true
                                layout.width
                                layout.flat
                                layout.limit)
                              align
                              out
                              buf))
                          buf))
                      (set! break-next false)))
                  (set! first false)))
              (format-rules-layout-text
                ")"
                (FormatLayout true layout.width layout.flat layout.limit)
                indent
                (if break-next
                  (format-rules-layout-hard-line
                    (FormatLayout true layout.width layout.flat layout.limit)
                    align
                    out
                    buf)
                  out)
                buf))]
          [_
            (format-rules-layout-cst
              node
              (FormatLayout true layout.width layout.flat layout.limit)
              indent
              col
              buf)])))))

(define (format-rules-layout-special-list
  [head : (& head cst.FormatCst)]
  [rest : (& rest (Slice cst.FormatCst))]
  [items : (& items (Slice cst.FormatCst))]
  [layout : FormatLayout]
  [indent : i64]
  [col : i64]
  [buf : (&mut buf fmt_buf.FmtRenderBuf)])
  (:cold) : i64
  (let
    [head-name : String (format-rules-node-symbol-name head)]
    (cond
      [(string.eq head-name "import")
        (format-rules-layout-inline-form "import" rest layout indent col buf)]
      [(string.eq head-name "include-str")
        (format-rules-layout-inline-form
          "include-str"
          rest
          layout
          indent
          col
          buf)]
      [(string.eq head-name "extern")
        (format-rules-layout-inline-form "extern" rest layout indent col buf)]
      [(string.eq head-name "define")
        (format-rules-layout-define rest layout indent col buf)]
      [(string.eq head-name "defmacro")
        (format-rules-layout-callable "defmacro" rest layout indent col buf)]
      [(string.eq head-name "defenum")
        (format-rules-layout-first-or-line-form
          "defenum"
          rest
          layout
          indent
          col
          buf)]
      [(string.eq head-name "defstruct")
        (format-rules-layout-first-or-line-form
          "defstruct"
          rest
          layout
          indent
          col
          buf)]
      [(string.eq head-name "lambda")
        (format-rules-layout-callable "lambda" rest layout indent col buf)]
      [(string.eq head-name "let")
        (format-rules-layout-let rest layout indent col buf)]
      [(string.eq head-name "if")
        (format-rules-layout-first-or-line-form "if" rest layout indent col buf)]
      [(string.eq head-name "while")
        (format-rules-layout-first-or-line-form
          "while"
          rest
          layout
          indent
          col
          buf)]
      ;; The prelude loops keep their first binding clause beside the head and
      ;; their body below it, like `while`.
      [(and
          (or
            (string.eq head-name "for")
            (string.eq head-name "any?")
            (string.eq head-name "all?"))
          (format-rules-loop-form-from? rest false))
        (format-rules-layout-first-or-line-form
          head-name
          rest
          layout
          indent
          col
          buf)]
      [(string.eq head-name "begin")
        (format-rules-layout-line-form "begin" rest layout indent col buf)]
      [(string.eq head-name "unsafe")
        (format-rules-layout-line-form "unsafe" rest layout indent col buf)]
      [(string.eq head-name "match")
        (match rest
          [(slice)
            (format-rules-layout-inline-form "match" rest layout indent col buf)]
          [(slice _ & _)
            (format-rules-layout-arms-form
              "match"
              rest
              true
              layout
              indent
              col
              buf)])]
      [(and
          (string.eq head-name "cond")
          (format-rules-arms-have-sequence? (& rest)))
        (format-rules-layout-arms-form "cond" rest false layout indent col buf)]
      [(string.eq head-name "specialization")
        (format-rules-layout-line-form
          "specialization"
          rest
          layout
          indent
          col
          buf)]
      [else (format-rules-layout-delimited "(" items ")" layout indent col buf)])))

(define (format-rules-layout-colon-list
  [rest : (& rest (Slice cst.FormatCst))]
  [items : (& items (Slice cst.FormatCst))]
  [layout : FormatLayout]
  [indent : i64]
  [col : i64]
  [buf : (&mut buf fmt_buf.FmtRenderBuf)])
  (:cold) : i64
  (match rest
    [(slice key & tail)
      (let
        [name : String (format-rules-node-symbol-name key)]
        (if (> (string.string-length name) 0)
          (if (string.eq name "spmd-callable")
            (format-rules-layout-line-form
              ":spmd-callable"
              tail
              layout
              indent
              col
              buf)
            (format-rules-layout-inline-form
              (str_cat.str-cat ":" name)
              tail
              layout
              indent
              col
              buf))
          (format-rules-layout-delimited "(" items ")" layout indent col buf)))]
    [_ (format-rules-layout-delimited "(" items ")" layout indent col buf)]))

(define (format-rules-layout-list
  [items : (& items (Slice cst.FormatCst))]
  [layout : FormatLayout]
  [indent : i64]
  [col : i64]
  [buf : (&mut buf fmt_buf.FmtRenderBuf)])
  (:cold) : i64
  (match items
    [(slice)
      (format-rules-layout-delimited "(" items ")" layout indent col buf)]
    [(slice head & rest)
      (if (format-rules-node-colon? (& head))
        (format-rules-layout-colon-list rest items layout indent col buf)
        (format-rules-layout-special-list head rest items layout indent col buf))]))

(define (format-rules-layout-forms-separator-state
  [previous-comment : bool]
  [previous-family : (& previous-family str)]
  [node : (& node cst.FormatCst)]
  [layout : FormatLayout]
  [indent : i64]
  [col : i64]
  [buf : (&mut buf fmt_buf.FmtRenderBuf)])
  (:cold) : i64
  (if previous-comment
    (format-rules-layout-hard-line layout indent col buf)
    (let
      [node-family : String (format-rules-top-form-family node)]
      (if (and
        (> (string.string-length previous-family) 0)
        (string.eq previous-family node-family))
        (format-rules-layout-hard-line layout indent col buf)
        (format-rules-layout-hard-line
          layout
          indent
          (format-rules-layout-hard-line layout indent col buf)
          buf)))))

(define (format-rules-layout-forms
  [slots : (& slots (Slice cst.FormatCst))]
  [layout : FormatLayout]
  [indent : i64]
  [col : i64]
  [buf : (&mut buf fmt_buf.FmtRenderBuf)])
  (:cold) : i64
  (if (= (length slots) 0)
    col
    (let
      [first : (& slots cst.FormatCst) (& (array-ref slots 0))]
      [end : i64 (length slots)]
      [out : i64 (format-rules-layout-cst first layout indent col buf)]
      [previous-comment : bool (format-rules-node-comment? first)]
      [previous-family : String (format-rules-top-form-family first)]
      (for [index (iterator.range 1 end)]
        (let
          [node : (& slots cst.FormatCst) (& (array-ref slots index))]
          (set!
            out
            (format-rules-layout-cst
              node
              layout
              indent
              (format-rules-layout-forms-separator-state
                previous-comment
                previous-family
                node
                layout
                indent
                out
                buf)
              buf))
          (match node
            [(Comment _ true) unit]
            [_
              (set! previous-comment (format-rules-node-comment? node))
              (set! previous-family (format-rules-top-form-family node))])))
      out)))

(define (format-rules-render-hard-line-into
  [indent : i64]
  [buf : (&mut buf fmt_buf.FmtRenderBuf)])
  (:cold) : i64
  (fmt_buf.render-newline-into! buf indent)
  indent)

(define (format-rules-render-gap-into
  [indent : i64]
  [buf : (&mut buf fmt_buf.FmtRenderBuf)])
  (:cold) : i64
  (format-rules-render-hard-line-into
    (format-rules-render-hard-line-into indent buf)
    buf))

(define (format-rules-render-forms-separator-state-into
  [previous-comment : bool]
  [previous-family : (& previous-family str)]
  [node : (& node cst.FormatCst)]
  [indent : i64]
  [buf : (&mut buf fmt_buf.FmtRenderBuf)])
  (:cold) : i64
  (if previous-comment
    (format-rules-render-hard-line-into indent buf)
    (let
      [node-family : String (format-rules-top-form-family node)]
      (if (and
        (> (string.string-length previous-family) 0)
        (string.eq previous-family node-family))
        (format-rules-render-hard-line-into indent buf)
        (format-rules-render-gap-into indent buf)))))

(define (format-rules-render-node-fragment-into
  [node : (& node cst.FormatCst)]
  [width : i64]
  [indent : i64]
  [col : i64]
  [buf : (&mut buf fmt_buf.FmtRenderBuf)])
  (:cold) : i64
  (format-rules-layout-cst
    node
    (FormatLayout true width false 0)
    indent
    col
    buf))

(define (format-rules-render-forms-into
  [slots : (& slots (Slice cst.FormatCst))]
  [width : i64]
  [indent : i64]
  [col : i64]
  [buf : (&mut buf fmt_buf.FmtRenderBuf)])
  (:cold) : i64
  (if (= (length slots) 0)
    col
    (let
      [first : (& slots cst.FormatCst) (& (array-ref slots 0))]
      [end : i64 (length slots)]
      [out : i64
        (format-rules-render-node-fragment-into first width indent col buf)]
      [previous-comment : bool (format-rules-node-comment? first)]
      [previous-family : String (format-rules-top-form-family first)]
      (for [index (iterator.range 1 end)]
        (let
          [node : (& slots cst.FormatCst) (& (array-ref slots index))]
          [after-separator : i64
            (format-rules-render-forms-separator-state-into
              previous-comment
              previous-family
              node
              indent
              buf)]
          (set!
            out
            (format-rules-render-node-fragment-into
              node
              width
              indent
              after-separator
              buf))
          (match node
            [(Comment _ true) unit]
            [_
              (set! previous-comment (format-rules-node-comment? node))
              (set! previous-family (format-rules-top-form-family node))])))
      out)))

(define (format-rules-render-cst-width
  [node : (& node cst.FormatCst)]
  [width : i64])
  (:cold) : String
  (let
    [buf : fmt_buf.FmtRenderBuf (fmt_buf.fmt-render-buf-new)]
    (match node
      [(Forms items)
        (format-rules-render-forms-into
          (cst.fmt-cst-list-view items)
          width
          0
          0
          (&mut buf))]
      [_ (format-rules-render-node-fragment-into node width 0 0 (&mut buf))])
    (fmt_buf.fmt-render-buf-string buf)))

(define (format-rules-render-source-width-result [src : String] [width : i64])
  (:cold) : ResultFormatString
  (let
    [tree (try (cst.parse-format-source-result src))]
    (Ok (format-rules-render-cst-width tree width))))