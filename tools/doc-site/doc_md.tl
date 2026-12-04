;; doc_md.tl - Constrained-Markdown scanner and HTML renderer for the
;; language reference pages. Splits the SPEC.md/README.md subset into
;; typed blocks and converts block/inline constructs to escaped HTML:
;;   `code`  -> <code>...</code>
;;   *em*    -> <em>...</em>     (also _em_)
;;   [t](u)  -> <a href="u">t</a>
;; All other text is HTML-escaped. An unmatched/degenerate marker (an opening
;; backtick/`*`/`_`/`[` with no valid closer) is emitted literally (escaped),
;; never dropped.
;;
;; Reuses the doc HTML/anchor rendering helpers through doc_site_doc_bridge.tl.
(import doc_site_doc_bridge as doc_bridge)
(import stdlib.string)
(import stdlib.byte_buf)
(import stdlib.vector)
(import stdlib.str_cat_runtime as str_cat)
(import (vector.vector String) as svec)

(defenum MdTableRow
  (Row svec.Vec))

(import (vector.vector MdTableRow core) as md_table_rows)

(defenum MdBlock
  (Heading i64 String)
  (Paragraph String)
  (Blockquote svec.Vec)
  (BulletList svec.Vec)
  (NumberedList svec.Vec)
  (CodeFence String String String)
  (Table svec.Vec md_table_rows.Vec)
  (Blank))

(import (vector.vector MdBlock core) as md_blocks)

(defenum MdScanBlock
  (Block i64 MdBlock))

(defenum MdScanRows
  (Rows i64 md_table_rows.Vec))

(defenum MdMaybeBlock
  (No)
  (Some MdBlock))

(defenum MdMaybeString
  (No)
  (Some String))

(define (md-table-row-list-empty) : md_table_rows.Vec
  (md_table_rows.new))

(define (md-table-row-list-count [items : (& items md_table_rows.Vec)]) : i64
  (md_table_rows.len items))

(define (md-table-row-list-ref
  [items : (& items md_table_rows.Vec)]
  [index : i64]) : MdTableRow
  (if (and (>= index 0) (< index (md_table_rows.len items)))
    (let
      [view : (& items (Slice MdTableRow)) (md_table_rows.view items)]
      (match (& (array-ref view index))
        [(Row cells) (Row (svec.clone-vec cells))]))
    (Row (svec.new))))

(define (md-block-copy [block : (& block MdBlock)]) : MdBlock
  (match block
    [(Heading level text) (Heading level (string.copy text))]
    [(Paragraph text) (Paragraph (string.copy text))]
    [(Blockquote lines) (Blockquote (svec.clone-vec lines))]
    [(BulletList items) (BulletList (svec.clone-vec items))]
    [(NumberedList items) (NumberedList (svec.clone-vec items))]
    [(CodeFence lang info body)
      (CodeFence (string.copy lang) (string.copy info) (string.copy body))]
    [(Table headers rows)
      (let
        [count : i64 (md_table_rows.len rows)]
        [copied : md_table_rows.Vec (md_table_rows.with-capacity count)]
        [i : i64 0]
        (while (< i count)
          (md_table_rows.push-ref! (&mut copied) (md-table-row-list-ref rows i))
          (set! i (+ i 1)))
        (Table (svec.clone-vec headers) copied))]
    [(Blank) Blank]))

(define (md-block-list-empty) : md_blocks.Vec
  (md_blocks.new))

(define (md-block-list-count [items : (& items md_blocks.Vec)]) : i64
  (md_blocks.len items))

(define (md-string-list-count [items : (& items svec.Vec)]) : i64
  (svec.len items))

(define (md-string-list-ref [items : (& items svec.Vec)] [index : i64]) : MdMaybeString
  (if (if (>= index 0)
    (< index (svec.len items))
    false)
    (Some (svec.get items index ""))
    No))

(define (md-string-list-ref-eq?
  [items : (& items svec.Vec)]
  [index : i64]
  [expected : String]) : bool
  (match (md-string-list-ref items index)
    [(Some actual) (string.eq actual expected)]
    [(No) false]))

(define (md-string-list-eq2?
  [items : svec.Vec]
  [first : String]
  [second : String]) : bool
  (and
    (= (md-string-list-count items) 2)
    (md-string-list-ref-eq? items 0 first)
    (md-string-list-ref-eq? items 1 second)))

(define (md-table-row-eq2?
  [row : MdTableRow]
  [first : String]
  [second : String]) : bool
  (match row
    [(Row cells) (md-string-list-eq2? cells first second)]))

(define (md-table-row-list-eq1?
  [rows : md_table_rows.Vec]
  [first : String]
  [second : String]) : bool
  (if (= (md-table-row-list-count rows) 1)
    (md-table-row-eq2? (md-table-row-list-ref rows 0) first second)
    false))

(define (md-block-list-ref [items : (& items md_blocks.Vec)] [index : i64]) : MdMaybeBlock
  (if (if (>= index 0)
    (< index (md-block-list-count items))
    false)
    (let
      [view : (& items (Slice MdBlock)) (md_blocks.view items)]
      (Some (md-block-copy (& (array-ref view index)))))
    No))

(define (md-check-heading?
  [blocks : (& blocks md_blocks.Vec)]
  [index : i64]
  [level : i64]
  [text : String]) : bool
  (match (md-block-list-ref blocks index)
    [(Some block)
      (match block
        [(Heading actual-level actual-text)
          (and (= actual-level level) (string.eq actual-text text))]
        [_ false])]
    [(No) false]))

(define (md-check-blank? [blocks : (& blocks md_blocks.Vec)] [index : i64]) : bool
  (match (md-block-list-ref blocks index)
    [(Some block)
      (match block
        [(Blank) true]
        [_ false])]
    [(No) false]))

(define (md-check-paragraph?
  [blocks : (& blocks md_blocks.Vec)]
  [index : i64]
  [text : String]) : bool
  (match (md-block-list-ref blocks index)
    [(Some block)
      (match block
        [(Paragraph actual) (string.eq actual text)]
        [_ false])]
    [(No) false]))

(define (md-check-blockquote2?
  [blocks : (& blocks md_blocks.Vec)]
  [index : i64]
  [first : String]
  [second : String]) : bool
  (match (md-block-list-ref blocks index)
    [(Some block)
      (match block
        [(Blockquote lines) (md-string-list-eq2? lines first second)]
        [_ false])]
    [(No) false]))

(define (md-check-bullet-list2?
  [blocks : (& blocks md_blocks.Vec)]
  [index : i64]
  [first : String]
  [second : String]) : bool
  (match (md-block-list-ref blocks index)
    [(Some block)
      (match block
        [(BulletList items) (md-string-list-eq2? items first second)]
        [_ false])]
    [(No) false]))

(define (md-check-numbered-list2?
  [blocks : (& blocks md_blocks.Vec)]
  [index : i64]
  [first : String]
  [second : String]) : bool
  (match (md-block-list-ref blocks index)
    [(Some block)
      (match block
        [(NumberedList items) (md-string-list-eq2? items first second)]
        [_ false])]
    [(No) false]))

(define (md-check-code-fence?
  [blocks : (& blocks md_blocks.Vec)]
  [index : i64]
  [lang : String]
  [meta : String]
  [body : String]) : bool
  (match (md-block-list-ref blocks index)
    [(Some block)
      (match block
        [(CodeFence actual-lang actual-meta actual-body)
          (and
            (string.eq actual-lang lang)
            (string.eq actual-meta meta)
            (string.eq actual-body body))]
        [_ false])]
    [(No) false]))

(define (md-check-table1?
  [blocks : (& blocks md_blocks.Vec)]
  [index : i64]
  [header-first : String]
  [header-second : String]
  [row-first : String]
  [row-second : String]) : bool
  (match (md-block-list-ref blocks index)
    [(Some block)
      (match block
        [(Table header rows)
          (and
            (md-string-list-eq2? header header-first header-second)
            (md-table-row-list-eq1? rows row-first row-second))]
        [_ false])]
    [(No) false]))

(define (md-vector-core-test-row [first : String] [second : String]) : MdTableRow
  (let
    [cells : svec.Vec (svec.with-capacity 2)]
    (svec.push-ref! (&mut cells) first)
    (svec.push-ref! (&mut cells) second)
    (Row cells)))

(define (md-vector-core-growth-order?) : bool
  (let
    [rows : md_table_rows.Vec (md_table_rows.with-capacity 1)]
    [blocks : md_blocks.Vec (md_blocks.with-capacity 1)]
    (md_table_rows.push-ref! (&mut rows) (md-vector-core-test-row "r0" "a"))
    (md_table_rows.push-ref! (&mut rows) (md-vector-core-test-row "r1" "b"))
    (md_table_rows.push-ref! (&mut rows) (md-vector-core-test-row "r2" "c"))
    (md_blocks.push-ref! (&mut blocks) (Paragraph "first"))
    (md_blocks.push-ref! (&mut blocks) Blank)
    (md_blocks.push-ref! (&mut blocks) (Heading 2 "third"))
    (and
      (= (md_table_rows.len (& rows)) 3)
      (= (md_table_rows.capacity (& rows)) 4)
      (md-table-row-eq2? (md-table-row-list-ref rows 0) "r0" "a")
      (md-table-row-eq2? (md-table-row-list-ref rows 2) "r2" "c")
      (= (md_blocks.len (& blocks)) 3)
      (= (md_blocks.capacity (& blocks)) 4)
      (md-check-paragraph? blocks 0 "first")
      (md-check-blank? blocks 1)
      (md-check-heading? blocks 2 2 "third"))))

(define (md-inline-space? [c : char]) : bool
  (or (= c ' ') (= c '\t')))

(define (md-newline? [c : char]) : bool
  (or (= c '\n') (= c '\r')))

(define (md-decimal-digit? [c : char]) : bool
  (and (>= c '0') (<= c '9')))

(define (md-trim-left [text : (& text str)]) : String
  (let
    [n : i64 (string.string-length text)]
    [i : i64 0]
    [done : bool false]
    (while (and (not done) (< i n))
      (if (md-inline-space? (string.string-ref text i))
        (set! i (+ i 1))
        (set! done true)))
    (string.substring text i (- n i))))

(define (md-trim-right [text : String]) : String
  (let
    [end : i64 (string.string-length (& text))]
    [done : bool false]
    (while (and (not done) (> end 0))
      (if (md-inline-space? (string.string-ref (& text) (- end 1)))
        (set! end (- end 1))
        (set! done true)))
    (string.substring (& text) 0 end)))

(define (md-trim [text : (& text str)]) : String
  (md-trim-right (md-trim-left text)))

(define (md-string-prefix-at? [text : String] [prefix : String] [start : i64]) : bool
  (let
    [text-len : i64 (string.string-length (& text))]
    [prefix-len : i64 (string.string-length (& prefix))]
    (if (< start 0)
      false
      (if (> (+ start prefix-len) text-len)
        false
        (let
          [i : i64 0]
          [ok : bool true]
          (while (and ok (< i prefix-len))
            (if (=
              (string.string-ref (& text) (+ start i))
              (string.string-ref (& prefix) i))
              (set! i (+ i 1))
              (set! ok false)))
          ok)))))

(define (md-string-prefix? [text : String] [prefix : String]) : bool
  (md-string-prefix-at? text prefix 0))

(define (md-line-end [src : (& src str)] [start : i64] [n : i64]) : i64
  (let
    [i : i64 start]
    [done : bool false]
    (while (and (not done) (< i n))
      (if (md-newline? (string.string-ref src i))
        (set! done true)
        (set! i (+ i 1))))
    i))

(define (md-next-line-start [src : (& src str)] [line-end : i64] [n : i64]) : i64
  (unless (< line-end n) (return line-end))
  (let
    [c : char (string.string-ref src line-end)]
    (unless (= c '\r') (return (+ line-end 1)))
    (unless (< (+ line-end 1) n) (return (+ line-end 1)))
    (if (= (string.string-ref src (+ line-end 1)) '\n')
      (+ line-end 2)
      (+ line-end 1))))

(define (md-line-at [src : (& src str)] [pos : i64] [n : i64]) : String
  (let
    [line-end : i64 (md-line-end src pos n)]
    (string.substring src pos (- line-end pos))))

(define (md-blank-line? [line : (& line str)]) : bool
  (= (string.string-length (md-trim line)) 0))

(define (md-heading-level [line : (& line str)]) : i64
  (let
    [trimmed : String (md-trim-left line)]
    [n : i64 (string.string-length (& trimmed))]
    [i : i64 0]
    (while (and (< i n) (= (string.string-ref (& trimmed) i) '#'))
      (set! i (+ i 1)))
    (unless (and (>= i 1) (<= i 6)) (return 0))
    (unless (< i n) (return 0))
    (if (md-inline-space? (string.string-ref (& trimmed) i))
      i
      0)))

(define (md-heading-text [line : String] [level : i64]) : String
  (let
    [trimmed : String (md-trim-left line)]
    (md-trim
      (string.substring
        (& trimmed)
        (+ level 1)
        (- (string.string-length (& trimmed)) (+ level 1))))))

(define (md-blockquote-start? [line : (& line str)]) : bool
  (let
    [trimmed : String (md-trim-left line)]
    (and
      (> (string.string-length (& trimmed)) 0)
      (= (string.string-ref (& trimmed) 0) '>'))))

(define (md-blockquote-text [line : String]) : String
  (let
    [trimmed : String (md-trim-left line)]
    [n : i64 (string.string-length (& trimmed))]
    (if (> n 1)
      (let
        [body : String (string.substring (& trimmed) 1 (- n 1))]
        (md-trim-right
          (if (and
            (> (string.string-length (& body)) 0)
            (md-inline-space? (string.string-ref (& body) 0)))
            (string.substring (& body) 1 (- (string.string-length (& body)) 1))
            body)))
      "")))

(define (md-bullet-start? [line : (& line str)]) : bool
  (let
    [trimmed : String (md-trim-left line)]
    [n : i64 (string.string-length (& trimmed))]
    (if (>= n 2)
      (if (or
        (= (string.string-ref (& trimmed) 0) '-')
        (= (string.string-ref (& trimmed) 0) '*'))
        (md-inline-space? (string.string-ref (& trimmed) 1))
        false)
      false)))

(define (md-bullet-text [line : String]) : String
  (let
    [trimmed : String (md-trim-left line)]
    (md-trim
      (string.substring (& trimmed) 2 (- (string.string-length (& trimmed)) 2)))))

(define (md-numbered-marker-end [line : (& line str)]) : i64
  (let
    [trimmed : String (md-trim-left line)]
    [n : i64 (string.string-length (& trimmed))]
    [i : i64 0]
    (while (and (< i n) (md-decimal-digit? (string.string-ref (& trimmed) i)))
      (set! i (+ i 1)))
    (unless (> i 0) (return (- 0 1)))
    (unless (< (+ i 1) n) (return (- 0 1)))
    (if (and
      (= (string.string-ref (& trimmed) i) '.')
      (md-inline-space? (string.string-ref (& trimmed) (+ i 1))))
      (+ i 2)
      (- 0 1))))

(define (md-numbered-start? [line : (& line str)]) : bool
  (>= (md-numbered-marker-end line) 0))

(define (md-numbered-text [line : String]) : String
  (let
    [trimmed : String (md-trim-left line)]
    [marker-end : i64 (md-numbered-marker-end line)]
    (md-trim
      (string.substring
        (& trimmed)
        marker-end
        (- (string.string-length (& trimmed)) marker-end)))))

(define (md-code-fence-start? [line : (& line str)]) : bool
  (md-string-prefix? (md-trim-left line) "```"))

(define (md-code-fence-info [line : String]) : String
  (let
    [trimmed : String (md-trim-left line)]
    (md-trim
      (string.substring (& trimmed) 3 (- (string.string-length (& trimmed)) 3)))))

(define (md-code-info-word-end [info : String]) : i64
  (let
    [n : i64 (string.string-length (& info))]
    [i : i64 0]
    [done : bool false]
    (while (and (not done) (< i n))
      (if (md-inline-space? (string.string-ref (& info) i))
        (set! done true)
        (set! i (+ i 1))))
    i))

(define (md-code-info-lang [info : (& info str)]) : String
  (let
    [trimmed : String (md-trim info)]
    [end : i64 (md-code-info-word-end (md-trim info))]
    (string.substring (& trimmed) 0 end)))

(define (md-code-info-meta [info : (& info str)]) : String
  (let
    [trimmed : String (md-trim info)]
    [n : i64 (string.string-length (md-trim info))]
    [end : i64 (md-code-info-word-end (md-trim info))]
    (if (< end n)
      (md-trim (string.substring (& trimmed) end (- n end)))
      "")))

(define (md-pipe-row-line? [line : (& line str)]) : bool
  (let
    [trimmed : String (md-trim line)]
    [n : i64 (string.string-length (md-trim line))]
    (if (and (> n 1) (= (string.string-ref (& trimmed) 0) '|'))
      (let
        [i : i64 1]
        [found : bool false]
        (while (and (not found) (< i n))
          (if (= (string.string-ref (& trimmed) i) '|')
            (set! found true)
            (set! i (+ i 1))))
        found)
      false)))

(define (md-table-delimiter-char? [c : char]) : bool
  (or (= c '|') (= c '-') (= c ':') (= c ' ') (= c '\t')))

(define (md-table-delimiter? [line : String]) : bool
  (let
    [trimmed : String (md-trim line)]
    [n : i64 (string.string-length (& trimmed))]
    [i : i64 0]
    [ok : bool (> n 0)]
    [has-dash : bool false]
    (while (and ok (< i n))
      (let
        [c : char (string.string-ref (& trimmed) i)]
        (if (= c '-')
          (set! has-dash true)
          (set! has-dash has-dash))
        (if (md-table-delimiter-char? c)
          (set! i (+ i 1))
          (set! ok false))))
    (and ok has-dash)))

(define (md-table-start-at? [src : (& src str)] [pos : i64] [n : i64]) : bool
  (let
    [line-end : i64 (md-line-end src pos n)]
    [line : String (string.substring src pos (- line-end pos))]
    [next : i64 (md-next-line-start src line-end n)]
    (if (and (md-pipe-row-line? line) (< next n))
      (let
        [next-end : i64 (md-line-end src next n)]
        [next-line : String (string.substring src next (- next-end next))]
        (md-table-delimiter? next-line))
      false)))

(define (md-strip-pipe-edges [line : (& line str)]) : String
  (let
    [trimmed : String (md-trim line)]
    [start : i64 0]
    [end : i64 (string.string-length (md-trim line))]
    (if (and (> end 0) (= (string.string-ref (& trimmed) 0) '|'))
      (set! start 1)
      (set! start start))
    (if (and (> end start) (= (string.string-ref (& trimmed) (- end 1)) '|'))
      (set! end (- end 1))
      (set! end end))
    (string.substring (& trimmed) start (- end start))))

(define (md-split-pipe-row [line : String]) : svec.Vec
  (let
    [body : String (md-strip-pipe-edges line)]
    [n : i64 (string.string-length (md-strip-pipe-edges line))]
    [i : i64 0]
    [segment-start : i64 0]
    [items : svec.Vec (svec.new)]
    (while (< i n)
      (if (= (string.string-ref (& body) i) '|')
        (begin
          (svec.push-ref!
            (&mut items)
            (md-trim
              (string.substring (& body) segment-start (- i segment-start))))
          (set! segment-start (+ i 1))
          (set! i (+ i 1)))
        (set! i (+ i 1))))
    (svec.push-ref!
      (&mut items)
      (md-trim (string.substring (& body) segment-start (- n segment-start))))
    items))

(define (md-block-start-at? [src : (& src str)] [pos : i64] [n : i64]) : bool
  (let
    [line : String (md-line-at src pos n)]
    (or
      (md-blank-line? line)
      (> (md-heading-level line) 0)
      (md-code-fence-start? line)
      (md-table-start-at? src pos n)
      (md-blockquote-start? line)
      (md-bullet-start? line)
      (md-numbered-start? line))))

(define (md-scan-code-fence [src : (& src str)] [pos : i64] [n : i64]) : MdScanBlock
  (let
    [line-end : i64 (md-line-end src pos n)]
    [line : String (string.substring src pos (- line-end pos))]
    [info : String (md-code-fence-info line)]
    [scan-pos : i64 (md-next-line-start src line-end n)]
    [body : String ""]
    [done : bool false]
    (while (and (not done) (< scan-pos n))
      (let
        [body-end : i64 (md-line-end src scan-pos n)]
        [body-line : String
          (string.substring src scan-pos (- body-end scan-pos))]
        [body-next : i64 (md-next-line-start src body-end n)]
        (if (md-code-fence-start? body-line)
          (begin
            (set! scan-pos body-next)
            (set! done true))
          (begin
            (set! body (string.concat3 body body-line "\n"))
            (set! scan-pos body-next)))))
    (Block
      scan-pos
      (CodeFence (md-code-info-lang info) (md-code-info-meta info) body))))

(define (md-scan-blockquote [src : (& src str)] [pos : i64] [n : i64]) : MdScanBlock
  (let
    [scan-pos : i64 pos]
    [items : svec.Vec (svec.new)]
    [done : bool false]
    (while (and (not done) (< scan-pos n))
      (let
        [line-end : i64 (md-line-end src scan-pos n)]
        [line : String (string.substring src scan-pos (- line-end scan-pos))]
        [next : i64 (md-next-line-start src line-end n)]
        (if (md-blockquote-start? line)
          (begin
            (svec.push-ref! (&mut items) (md-blockquote-text line))
            (set! scan-pos next))
          (set! done true))))
    (Block scan-pos (Blockquote items))))

(define (md-scan-bullet-list [src : (& src str)] [pos : i64] [n : i64]) : MdScanBlock
  (let
    [scan-pos : i64 pos]
    [items : svec.Vec (svec.new)]
    [done : bool false]
    (while (and (not done) (< scan-pos n))
      (let
        [line-end : i64 (md-line-end src scan-pos n)]
        [line : String (string.substring src scan-pos (- line-end scan-pos))]
        [next : i64 (md-next-line-start src line-end n)]
        (if (md-bullet-start? line)
          (begin
            (svec.push-ref! (&mut items) (md-bullet-text line))
            (set! scan-pos next))
          (set! done true))))
    (Block scan-pos (BulletList items))))

(define (md-scan-numbered-list [src : (& src str)] [pos : i64] [n : i64]) : MdScanBlock
  (let
    [scan-pos : i64 pos]
    [items : svec.Vec (svec.new)]
    [done : bool false]
    (while (and (not done) (< scan-pos n))
      (let
        [line-end : i64 (md-line-end src scan-pos n)]
        [line : String (string.substring src scan-pos (- line-end scan-pos))]
        [next : i64 (md-next-line-start src line-end n)]
        (if (md-numbered-start? line)
          (begin
            (svec.push-ref! (&mut items) (md-numbered-text line))
            (set! scan-pos next))
          (set! done true))))
    (Block scan-pos (NumberedList items))))

(define (md-scan-table-rows [src : (& src str)] [pos : i64] [n : i64]) : MdScanRows
  (let
    [scan-pos : i64 pos]
    [rows : md_table_rows.Vec (md-table-row-list-empty)]
    [done : bool false]
    (while (and (not done) (< scan-pos n))
      (let
        [line-end : i64 (md-line-end src scan-pos n)]
        [line : String (string.substring src scan-pos (- line-end scan-pos))]
        [next : i64 (md-next-line-start src line-end n)]
        (if (md-pipe-row-line? line)
          (begin
            (md_table_rows.push-ref! (&mut rows) (Row (md-split-pipe-row line)))
            (set! scan-pos next))
          (set! done true))))
    (Rows scan-pos rows)))

(define (md-scan-table [src : (& src str)] [pos : i64] [n : i64]) : MdScanBlock
  (let
    [header-end : i64 (md-line-end src pos n)]
    [header-line : String (string.substring src pos (- header-end pos))]
    [delimiter-pos : i64 (md-next-line-start src header-end n)]
    [delimiter-end : i64 (md-line-end src delimiter-pos n)]
    [body-pos : i64 (md-next-line-start src delimiter-end n)]
    (match (md-scan-table-rows src body-pos n)
      [(Rows next rows)
        (Block next (Table (md-split-pipe-row header-line) rows))])))

(define (md-scan-paragraph [src : (& src str)] [pos : i64] [n : i64]) : MdScanBlock
  (let
    [scan-pos : i64 pos]
    [text : String ""]
    [done : bool false]
    (while (and (not done) (< scan-pos n))
      (let
        [line-end : i64 (md-line-end src scan-pos n)]
        [line : String (string.substring src scan-pos (- line-end scan-pos))]
        [next : i64 (md-next-line-start src line-end n)]
        (if (md-block-start-at? src scan-pos n)
          (set! done true)
          (begin
            (set!
              text
              (if (= (string.string-length (& text)) 0)
                (md-trim line)
                (str_cat.str-cat text " " (md-trim line))))
            (set! scan-pos next)))))
    (Block scan-pos (Paragraph text))))

(define (md-scan-block-at [src : (& src str)] [pos : i64] [n : i64]) : MdScanBlock
  (let
    [line-end : i64 (md-line-end src pos n)]
    [line : String (string.substring src pos (- line-end pos))]
    [next : i64 (md-next-line-start src line-end n)]
    [level : i64 (md-heading-level line)]
    (cond
      [(md-blank-line? line) (Block next (Blank))]
      [(md-code-fence-start? line) (md-scan-code-fence src pos n)]
      [(> level 0) (Block next (Heading level (md-heading-text line level)))]
      [(md-table-start-at? src pos n) (md-scan-table src pos n)]
      [(md-blockquote-start? line) (md-scan-blockquote src pos n)]
      [(md-bullet-start? line) (md-scan-bullet-list src pos n)]
      [(md-numbered-start? line) (md-scan-numbered-list src pos n)]
      [else (md-scan-paragraph src pos n)])))

(define (md-scan-blocks [src : (& src str)]) : md_blocks.Vec
  (let
    [n : i64 (string.string-length src)]
    [pos : i64 0]
    [blocks : md_blocks.Vec (md-block-list-empty)]
    (while (< pos n)
      (match (md-scan-block-at src pos n)
        [(Block next block)
          (md_blocks.push-ref! (&mut blocks) block)
          (set! pos next)]))
    blocks))

;: Index of the first `target` char at or after `from`; returns the string
;: length (a never-an-index sentinel) when there is no such character.
(define (md-find-char [text : (& text str)] [from : i64] [target : char]) : i64
  (let
    [i : i64 from]
    [n : i64 (string.string-length text)]
    [found : i64 (string.string-length text)]
    (while (and (< i n) (= found n))
      (set!
        found
        (if (= (string.string-ref text i) target)
          i
          found))
      (set! i (+ i 1)))
    found))

;: HTML-escape the single character at `idx` (reuses the doc_html entity escaper).
(define (md-escape-char [text : (& text str)] [idx : i64]) : String
  (doc_bridge.bridge-doc-html-escape (string.substring text idx 1)))

;: Render a well-formed `[label](url)` link given the `[` at `lbracket`, the `]`
;: at `jclose`, and the `)` at `kclose`. Label and URL are HTML-escaped.
(define (md-render-link
  [text : (& text str)]
  [lbracket : i64]
  [jclose : i64]
  [kclose : i64]) : String
  (let
    [label : String
      (doc_bridge.bridge-doc-html-escape
        (string.substring text (+ lbracket 1) (- jclose (+ lbracket 1))))]
    [url : String
      (doc_bridge.bridge-doc-html-escape
        (string.substring text (+ jclose 2) (- kclose (+ jclose 2))))]
    (str_cat.str-cat "<a href=\"" url "\">" label "</a>")))

;: Inline-render `text` to HTML: `code`, *em*/_em_, [t](u), everything else
;: HTML-escaped; unmatched markers are emitted literally.
(define (md-render-inline [text : String]) : String
  (let
    [i : i64 0]
    [n : i64 (string.string-length (& text))]
    [out : String ""]
    (while (< i n)
      (let
        [c : char (string.string-ref (& text) i)]
        (cond
          [(= c '`')
            (let
              [j : i64 (md-find-char text (+ i 1) '`')]
              (if (< j n)
                (begin
                  (set!
                    out
                    (str_cat.str-cat
                      out
                      "<code>"
                      (doc_bridge.bridge-doc-html-escape
                        (string.substring (& text) (+ i 1) (- j (+ i 1))))
                      "</code>"))
                  (set! i (+ j 1)))
                (begin
                  (set! out (string.concat3 out (md-escape-char text i) ""))
                  (set! i (+ i 1)))))]
          [(or (= c '*') (= c '_'))
            (let
              [j : i64 (md-find-char text (+ i 1) c)]
              (if (< j n)
                (begin
                  (set!
                    out
                    (str_cat.str-cat
                      out
                      "<em>"
                      (doc_bridge.bridge-doc-html-escape
                        (string.substring (& text) (+ i 1) (- j (+ i 1))))
                      "</em>"))
                  (set! i (+ j 1)))
                (begin
                  (set! out (string.concat3 out (md-escape-char text i) ""))
                  (set! i (+ i 1)))))]
          [(= c '[')
            (let
              [jclose : i64 (md-find-char text (+ i 1) ']')]
              (if (< jclose n)
                (if (< (+ jclose 1) n)
                  (if (= (string.string-ref (& text) (+ jclose 1)) '(')
                    (let
                      [kclose : i64 (md-find-char text (+ jclose 2) ')')]
                      (if (< kclose n)
                        (begin
                          (set!
                            out
                            (string.concat3
                              out
                              (md-render-link text i jclose kclose)
                              ""))
                          (set! i (+ kclose 1)))
                        (begin
                          (set!
                            out
                            (string.concat3 out (md-escape-char text i) ""))
                          (set! i (+ i 1)))))
                    (begin
                      (set! out (string.concat3 out (md-escape-char text i) ""))
                      (set! i (+ i 1))))
                  (begin
                    (set! out (string.concat3 out (md-escape-char text i) ""))
                    (set! i (+ i 1))))
                (begin
                  (set! out (string.concat3 out (md-escape-char text i) ""))
                  (set! i (+ i 1)))))]
          [else
            (set! out (string.concat3 out (md-escape-char text i) ""))
            (set! i (+ i 1))])))
    out))

;: Render a heading with the same deterministic anchor scheme used by API docs.
(define (md-render-heading [level : i64] [text : String]) : String
  (let
    [level-text : String (string.int->string level)]
    [anchor : String (doc_bridge.bridge-doc-render-anchor text)]
    (str_cat.str-cat
      "<h"
      (string.copy (& level-text))
      " id=\""
      (doc_bridge.bridge-doc-html-escape anchor)
      "\">"
      (md-render-inline text)
      "</h"
      level-text
      ">\n")))

(define (md-render-paragraph [text : String]) : String
  (str_cat.str-cat "<p>" (md-render-inline text) "</p>\n"))

(define (md-render-inline-lines-from [lines : svec.Vec] [index : i64]) : String
  (if (>= index (svec.len (& lines)))
    ""
    (let
      [head : String (svec.get (& lines) index "")]
      (if (= (+ index 1) (svec.len (& lines)))
        (md-render-inline head)
        (str_cat.str-cat
          (md-render-inline head)
          "<br>\n"
          (md-render-inline-lines-from lines (+ index 1)))))))

(define (md-render-inline-lines [lines : svec.Vec]) : String
  (md-render-inline-lines-from lines 0))

(define (md-render-blockquote [lines : svec.Vec]) : String
  (str_cat.str-cat
    "<blockquote>\n<p>"
    (md-render-inline-lines lines)
    "</p>\n"
    "</blockquote>\n"
    ""))

(define (md-render-list-items-from [items : svec.Vec] [index : i64]) : String
  (if (>= index (svec.len (& items)))
    ""
    (str_cat.str-cat
      "<li>"
      (md-render-inline (svec.get (& items) index ""))
      "</li>\n"
      (md-render-list-items-from items (+ index 1)))))

(define (md-render-list-items [items : svec.Vec]) : String
  (md-render-list-items-from items 0))

(define (md-render-bullet-list [items : svec.Vec]) : String
  (str_cat.str-cat "<ul>\n" (md-render-list-items items) "</ul>\n"))

(define (md-render-numbered-list [items : svec.Vec]) : String
  (str_cat.str-cat "<ol>\n" (md-render-list-items items) "</ol>\n"))

(define (md-render-code-fence [lang : String] [meta : String] [body : String]) : String
  (doc_bridge.bridge-doc-html-code-block-with-info lang meta body))

(define (md-render-table-header-cells-from [cells : svec.Vec] [index : i64]) : String
  (if (>= index (svec.len (& cells)))
    ""
    (str_cat.str-cat
      "<th>"
      (md-render-inline (svec.get (& cells) index ""))
      "</th>"
      (md-render-table-header-cells-from cells (+ index 1)))))

(define (md-render-table-header-cells [cells : svec.Vec]) : String
  (md-render-table-header-cells-from cells 0))

(define (md-render-table-data-cells-from [cells : svec.Vec] [index : i64]) : String
  (if (>= index (svec.len (& cells)))
    ""
    (str_cat.str-cat
      "<td>"
      (md-render-inline (svec.get (& cells) index ""))
      "</td>"
      (md-render-table-data-cells-from cells (+ index 1)))))

(define (md-render-table-data-cells [cells : svec.Vec]) : String
  (md-render-table-data-cells-from cells 0))

(define (md-render-table-row [row : MdTableRow]) : String
  (match row
    [(Row cells)
      (str_cat.str-cat "<tr>" (md-render-table-data-cells cells) "</tr>\n")]))

(define (md-render-table-rows-from [rows : md_table_rows.Vec] [index : i64]) : String
  (if (>= index (md-table-row-list-count rows))
    ""
    (str_cat.str-cat
      (md-render-table-row (md-table-row-list-ref rows index))
      (md-render-table-rows-from rows (+ index 1)))))

(define (md-render-table-rows [rows : md_table_rows.Vec]) : String
  (md-render-table-rows-from rows 0))

(define (md-render-table [header : svec.Vec] [rows : md_table_rows.Vec]) : String
  (str_cat.str-cat
    "<table>\n<thead>\n<tr>"
    (md-render-table-header-cells header)
    "</tr>\n</thead>\n<tbody>\n"
    (md-render-table-rows rows)
    "</tbody>\n</table>\n"))

(define (md-render-block [block : MdBlock]) : String
  (match block
    [(Heading level text) (md-render-heading level text)]
    [(Paragraph text) (md-render-paragraph text)]
    [(Blockquote lines) (md-render-blockquote lines)]
    [(BulletList items) (md-render-bullet-list items)]
    [(NumberedList items) (md-render-numbered-list items)]
    [(CodeFence lang meta body) (md-render-code-fence lang meta body)]
    [(Table header rows) (md-render-table header rows)]
    [(Blank) ""]))

;; Markdown fragments use lowercase heading words, while the existing API-style
;; ids remain the authority for search records. Add aliases without replacing
;; those ids; reserve every original id before assigning unique alias suffixes.
(define (md-heading-fragment [text : (& text str)]) : String
  (let
    [out : byte_buf.ByteBuf (byte_buf.new)]
    [i : i64 0]
    (while (< i (string.string-length text))
      (let
        [code : i64 (cast (string.string-ref text i) : i64)]
        (cond
          [(and (>= code 65) (<= code 90))
            (set! out (byte_buf.push out (cast (+ code 32) : u8)))]
          [(or (= code 32) (= code 9)) (set! out (byte_buf.push out 45))]
          [(or
              (and (>= code 97) (<= code 122))
              (and (>= code 48) (<= code 57))
              (= code 45)
              (= code 95)
              (>= code 128))
            (set! out (byte_buf.push out (cast code : u8)))]
          [else unit])
        (set! i (+ i 1))))
    (byte_buf.to-string out)))

(define (md-render-blocks [blocks : md_blocks.Vec]) : String
  (let
    [seen : svec.Vec (svec.new)]
    [out : byte_buf.ByteBuf (byte_buf.new)]
    [view : (& blocks (Slice MdBlock)) (md_blocks.view (& blocks))]
    [count : i64 (array-length view)]
    [i : i64 0]
    (while (< i count)
      (match (& (array-ref view i))
        [(Heading _ text)
          (svec.push-ref!
            (&mut seen)
            (doc_bridge.bridge-doc-render-anchor (string.copy text)))]
        [_ unit])
      (set! i (+ i 1)))
    (set! i 0)
    (while (< i count)
      (let
        [block : MdBlock (md-block-copy (& (array-ref view i)))]
        (match (& block)
          [(Heading _ text)
            (let
              [fragment : String (md-heading-fragment text)]
              [alias : String (string.copy (& fragment))]
              [suffix : i64 0]
              (unless
                (= (string.string-length fragment) 0)
                (while (svec.contains? (& seen) (& alias))
                  (set! suffix (+ suffix 1))
                  (set!
                    alias
                    (str_cat.str-cat
                      (string.copy (& fragment))
                      "-"
                      (string.int->string suffix))))
                (svec.push-ref! (&mut seen) (string.copy (& alias)))
                (set!
                  out
                  (byte_buf.append-string
                    out
                    (str_cat.str-cat
                      "<a id=\""
                      (doc_bridge.bridge-doc-html-escape alias)
                      "\"></a>\n")))))]
          [_ unit])
        (set! out (byte_buf.append-string out (md-render-block block)))
        (set! i (+ i 1))))
    (byte_buf.to-string out)))

(define (md-render-html [src : String]) : String
  (md-render-blocks (md-scan-blocks src)))

(define (md-string-contains-at?
  [haystack : (& haystack str)]
  [needle : (& needle str)]
  [start : i64]) : bool
  (let
    [h : i64 (string.string-length haystack)]
    [n : i64 (string.string-length needle)]
    [i : i64 0]
    [ok : bool true]
    (if (> (+ start n) h)
      false
      (begin
        (while (and ok (< i n))
          (if (=
            (string.string-ref haystack (+ start i))
            (string.string-ref needle i))
            (set! i (+ i 1))
            (set! ok false)))
        ok))))

(define (md-string-contains?
  [haystack : (& haystack str)]
  [needle : (& needle str)]) : bool
  (let
    [h : i64 (string.string-length haystack)]
    [n : i64 (string.string-length needle)]
    [i : i64 0]
    [found : bool false]
    (if (= n 0)
      true
      (begin
        (while (and (not found) (<= (+ i n) h))
          (if (md-string-contains-at? haystack needle i)
            (set! found true)
            (set! i (+ i 1))))
        found))))

(define (md-render-block-smoke-result
  [fixture : String]
  [blocks : md_blocks.Vec]) : i64
  (let
    [html : String (md-render-blocks blocks)]
    (unless
      (md-string-contains?
        html
        (str_cat.str-cat
          "<h1 id=\""
          (doc_bridge.bridge-doc-render-anchor "Title `x`")
          "\">Title <code>x</code></h1>\n"
          ""
          ""))
      (return 109))
    (unless
      (md-string-contains?
        (md-render-block (Heading 6 "Deep Heading"))
        "<h6 id=\"tl-Deep_20Heading\">Deep Heading</h6>\n")
      (return 110))
    (unless
      (md-string-contains? html "<p>Paragraph with <em>em</em></p>\n")
      (return 111))
    (unless
      (md-string-contains?
        html
        "<blockquote>\n<p>quote <a href=\"b\">a</a><br>\nsecond</p>\n</blockquote>\n")
      (return 112))
    (unless
      (md-string-contains? html "<ul>\n<li>one</li>\n<li>two</li>\n</ul>\n")
      (return 113))
    (unless
      (md-string-contains?
        html
        "<ol>\n<li>first</li>\n<li>second</li>\n</ol>\n")
      (return 114))
    (unless
      (md-string-contains?
        html
        "<pre><code class=\"language-typelisp\" data-meta=\"run expect=42\">(<span class=\"tl-syn-keyword\">define</span> <span class=\"tl-syn-definition\">x</span> : <span class=\"tl-syn-type\">i64</span> <span class=\"tl-syn-number\">1</span>)\n<span class=\"tl-syn-comment\">; &lt;tag&gt; &amp; value</span>\n</code></pre>\n")
      (return 115))
    (unless
      (md-string-contains?
        html
        "<table>\n<thead>\n<tr><th>Name</th><th>Type</th></tr>\n</thead>\n<tbody>\n<tr><td>x</td><td>i64</td></tr>\n</tbody>\n</table>\n")
      (return 116))
    (unless (string.eq (md-render-html fixture) html) (return 117))
    42))

;; ---- self-test (driven by doc_md_smoke.tl) ----
(define (compiler-doc-md-block-self-test) : i64
  (let
    [fixture : String
      (str_cat.str-cat
        "# Title `x`\n\n"
        "Paragraph with *em*\n"
        "> quote [a](b)\n> second\n"
        "- one\n- two\n"
        "1. first\n2. second\n"
        "```typelisp run expect=42\n(define x : i64 1)\n; <tag> & value\n```\n"
        "| Name | Type |\n| --- | --- |\n| x | i64 |\n")]
    [blocks : md_blocks.Vec (md-scan-blocks fixture)]
    (unless (= (md-block-list-count blocks) 8) (return 100))
    (unless (md-check-heading? blocks 0 1 "Title `x`") (return 101))
    (unless (md-check-blank? blocks 1) (return 102))
    (unless (md-check-paragraph? blocks 2 "Paragraph with *em*") (return 103))
    (unless
      (md-check-blockquote2? blocks 3 "quote [a](b)" "second")
      (return 104))
    (unless (md-check-bullet-list2? blocks 4 "one" "two") (return 105))
    (unless (md-check-numbered-list2? blocks 5 "first" "second") (return 106))
    (unless
      (md-check-code-fence?
        blocks
        6
        "typelisp"
        "run expect=42"
        "(define x : i64 1)\n; <tag> & value\n")
      (return 107))
    (unless (md-check-table1? blocks 7 "Name" "Type" "x" "i64") (return 108))
    (unless (md-vector-core-growth-order?) (return 118))
    (md-render-block-smoke-result fixture blocks)))

(define (compiler-doc-md-self-test) : i64
  (unless (string.eq (md-render-inline "plain text") "plain text") (return 0))
  (unless
    (string.eq (md-render-inline "a `b` c") "a <code>b</code> c")
    (return 1))
  (unless (string.eq (md-render-inline "x *y* z") "x <em>y</em> z") (return 2))
  (unless (string.eq (md-render-inline "u _v_ w") "u <em>v</em> w") (return 3))
  (unless
    (string.eq
      (md-render-inline "see [docs](https://x/y)")
      "see <a href=\"https://x/y\">docs</a>")
    (return 4))
  (unless
    (string.eq (md-render-inline "1 < 2 & 3 > 0") "1 &lt; 2 &amp; 3 &gt; 0")
    (return 5))
  (unless
    (string.eq (md-render-inline "code `a<b`") "code <code>a&lt;b</code>")
    (return 6))
  (unless (string.eq (md-render-inline "bare [link") "bare [link") (return 7))
  (compiler-doc-md-block-self-test))