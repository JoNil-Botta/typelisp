;; format_cst.tl - Neutral formatter CST over format_tokens.tl.
;;
;; The CST keeps enough shape for a formatter without committing to final
;; layout: atoms keep original token spelling, comments stay as trivia nodes,
;; and parenthesized/bracketed lists keep their delimiter kind.
(import compiler_owned_view as owned_view)
(import stdlib.string)
(import format_tokens as tokens)

(defenum FormatCst
  (Atom tokens.FormatToken)
  (Comment String bool)
  (Prefix tokens.FormatToken (Box FormatCst))
  (Projection (Box FormatCst) String)
  (List (Box FormatCstList))
  (BracketList (Box FormatCstList))
  (Forms (Box FormatCstList)))

;; A list is a contiguous slice `slots[start .. start + len)`. Tails share the
;; backing array, so stepping is index arithmetic instead of a pointer chase,
;; and every walker can also take the whole run at once.
(defstruct FormatCstList
  (slots (__tl_dyn-array FormatCst))
  (start i64)
  (len i64))

(defstruct FormatCstVec
  (slots (__tl_dyn-array FormatCst))
  (len i64))

(defenum FormatCstListStep
  (Empty)
  (Item FormatCst FormatCstList))

(defenum FormatParsedCst
  (Parsed FormatCst i64))

(defenum FormatParsedCstList
  (ParsedList FormatCstList i64))

(defenum ResultFormatCst
  (Ok FormatCst)
  (Err tokens.FormatSourceError))

(defenum ResultFormatParsedCst
  (Ok FormatParsedCst)
  (Err tokens.FormatSourceError))

(defenum ResultFormatParsedCstList
  (Ok FormatParsedCstList)
  (Err tokens.FormatSourceError))

(defenum ResultFormatParseSeqEnd
  (Ok i64)
  (Err tokens.FormatSourceError))

(define (format-cst-vec-new)
  (:cold) : FormatCstVec
  (FormatCstVec (__tl_make-array FormatCst 4) 0))

(define (format-cst-vec-copy-range!
  [dst : (&mut dst (__tl_dyn-array FormatCst))]
  [src : (& src (__tl_dyn-array FormatCst))]
  [index : i64]
  [count : i64])
  (:cold) : unit
  (unless
    (>= index count)
    (set!
      (array-ref dst index)
      (owned_view.compiler-owned-element-view src index))
    (format-cst-vec-copy-range! dst src (+ index 1) count)))

(define (format-cst-vec-grow! [v : (&mut v FormatCstVec)])
  (:cold) : unit
  (let
    [count : i64 v.len]
    [old-cap : i64 (array-length v.slots)]
    [new-cap : i64
      (if (< old-cap 1)
        1
        (* old-cap 2))]
    [bigger : (__tl_dyn-array FormatCst) (__tl_make-array FormatCst new-cap)]
    (format-cst-vec-copy-range! (&mut bigger) (& v.slots) 0 count)
    (set! v.slots bigger)))

(define (format-cst-vec-push! [v : (&mut v FormatCstVec)] [value : FormatCst])
  (:cold) : unit
  (if (< v.len (array-length v.slots))
    unit
    (format-cst-vec-grow! v))
  (let
    [index : i64 v.len]
    (set! (array-ref v.slots index) value)
    (set! v.len (+ index 1))))

(define (fmt-cst-list-nil)
  (:cold) : FormatCstList
  (FormatCstList (__tl_make-array FormatCst 0) 0 0))

(define (fmt-cst-list-from-vec [items : FormatCstVec])
  (:cold) : FormatCstList
  (FormatCstList items.slots 0 items.len))

(define (fmt-cst-vec-push-list!
  [v : (&mut v FormatCstVec)]
  [items : FormatCstList])
  (:cold) : unit
  (match (fmt-cst-list-step items)
    [(Empty) unit]
    [(Item node rest)
      (format-cst-vec-push! v node)
      (fmt-cst-vec-push-list! v rest)]))

(define (fmt-cst-list-cons [head : FormatCst] [rest : FormatCstList])
  (:cold) : FormatCstList
  (let
    [out : FormatCstVec (format-cst-vec-new)]
    (format-cst-vec-push! (&mut out) head)
    (fmt-cst-vec-push-list! (&mut out) rest)
    (fmt-cst-list-from-vec out)))

(define (fmt-cst-list-step [items : (& items FormatCstList)])
  (:cold) : FormatCstListStep
  (let
    [items : FormatCstList
      (owned_view.compiler-owned-reference-shared-view items)]
    [start : i64 items.start]
    [count : i64 items.len]
    (if (<= count 0)
      (Empty)
      (Item
        (owned_view.compiler-owned-array-element-shared-view items.slots start)
        (FormatCstList items.slots (+ start 1) (- count 1))))))

(define (fmt-cst-list-empty? [items : (& items FormatCstList)])
  (:cold) : bool
  (<= items.len 0))

(define (fmt-unexpected-closing [tag : i64])
  (:cold) : bool
  (or (= tag (tokens.fmt-tag-rparen)) (= tag (tokens.fmt-tag-rbracket))))

(define (fmt-prefix-tag? [tag : i64])
  (:cold) : bool
  (or
    (= tag (tokens.fmt-tag-quote))
    (= tag (tokens.fmt-tag-backtick))
    (= tag (tokens.fmt-tag-comma))
    (= tag (tokens.fmt-tag-comma-at))))

(define (fmt-parse-seq-into-result
  [stream : tokens.FormatTokenStream]
  [idx : i64]
  [stop-tag : i64]
  [items : (&mut items FormatCstVec)])
  (:cold) : ResultFormatParseSeqEnd
  (let
    [tag : i64 (tokens.format-token-tag (tokens.format-token-at stream idx))]
    (cond
      [(= tag (tokens.fmt-tag-end))
        (if (= stop-tag 0)
          (Ok idx)
          (Err
            (tokens.FormatSourceError
              "format cst: unclosed delimiter"
              (tokens.format-token-span stream idx))))]
      [(and (!= stop-tag 0) (= tag stop-tag)) (Ok (+ idx 1))]
      [(fmt-unexpected-closing tag)
        (Err
          (tokens.FormatSourceError
            "format cst: unexpected closing delimiter"
            (tokens.format-token-span stream idx)))]
      [else
        (let
          [parsed
            (try
              (fmt-parse-one-result
                (owned_view.compiler-owned-shared-view stream)
                idx))]
          (match parsed
            [(Parsed node next)
              (format-cst-vec-push! items node)
              (fmt-parse-seq-into-result stream next stop-tag items)]))])))

(define (fmt-parse-seq-result
  [stream : tokens.FormatTokenStream]
  [idx : i64]
  [stop-tag : i64])
  (:cold) : ResultFormatParsedCstList
  (let
    [tag : i64 (tokens.format-token-tag (tokens.format-token-at stream idx))]
    (cond
      [(= tag (tokens.fmt-tag-end))
        (if (= stop-tag 0)
          (Ok (ParsedList (fmt-cst-list-nil) idx))
          (Err
            (tokens.FormatSourceError
              "format cst: unclosed delimiter"
              (tokens.format-token-span stream idx))))]
      [(and (!= stop-tag 0) (= tag stop-tag))
        (Ok (ParsedList (fmt-cst-list-nil) (+ idx 1)))]
      [(fmt-unexpected-closing tag)
        (Err
          (tokens.FormatSourceError
            "format cst: unexpected closing delimiter"
            (tokens.format-token-span stream idx)))]
      [else
        (let
          [items : FormatCstVec (format-cst-vec-new)]
          [parsed
            (try
              (fmt-parse-one-result
                (owned_view.compiler-owned-shared-view stream)
                idx))]
          (match parsed
            [(Parsed node next)
              (format-cst-vec-push! (&mut items) node)
              (let
                [final
                  (try
                    (fmt-parse-seq-into-result
                      stream
                      next
                      stop-tag
                      (&mut items)))]
                (Ok (ParsedList (fmt-cst-list-from-vec items) final)))]))])))

(define (fmt-parse-one-primary-result
  [stream : tokens.FormatTokenStream]
  [idx : i64])
  (:cold) : ResultFormatParsedCst
  (let
    [tok : tokens.FormatToken (tokens.format-token-at stream idx)]
    [tag : i64 (tokens.format-token-tag (tokens.format-token-at stream idx))]
    (cond
      [(= tag (tokens.fmt-tag-lparen))
        (let
          [parsed
            (try
              (fmt-parse-seq-result stream (+ idx 1) (tokens.fmt-tag-rparen)))]
          (match parsed
            [(ParsedList items next) (Ok (Parsed (List (box items)) next))]))]
      [(= tag (tokens.fmt-tag-lbracket))
        (let
          [parsed
            (try
              (fmt-parse-seq-result stream (+ idx 1) (tokens.fmt-tag-rbracket)))]
          (match parsed
            [(ParsedList items next)
              (Ok (Parsed (BracketList (box items)) next))]))]
      [(= tag (tokens.fmt-tag-comment))
        (let
          [text : String (tokens.format-token-text tok)]
          [n : i64 (string.string-length text)]
          [end : i64 n]
          (while (and (> end 0) (= (string.string-ref text (- end 1)) '\r'))
            (-= end 1))
          (Ok
            (Parsed
              (Comment
                (if (= end n)
                  text
                  (string.substring text 0 end))
                (tokens.format-comment-trailing? (& stream) idx))
              (+ idx 1))))]
      [(fmt-prefix-tag? tag)
        (let
          [parsed (try (fmt-parse-one-result stream (+ idx 1)))]
          (match parsed
            [(Parsed child next) (Ok (Parsed (Prefix tok (box child)) next))]))]
      [(fmt-unexpected-closing tag)
        (Err
          (tokens.FormatSourceError
            "format cst: unexpected closing delimiter"
            (tokens.format-token-span stream idx)))]
      [(= tag (tokens.fmt-tag-end))
        (Err
          (tokens.FormatSourceError
            "format cst: unexpected end"
            (tokens.format-token-span stream idx)))]
      [else (Ok (Parsed (Atom tok) (+ idx 1)))])))

(define (fmt-token-end [stream : tokens.FormatTokenStream] [idx : i64])
  (:cold) : i64
  (+
    (tokens.format-token-start stream idx)
    (string.string-length
      (tokens.format-token-text (tokens.format-token-at stream idx)))))

(define (fmt-tokens-adjacent?
  [stream : tokens.FormatTokenStream]
  [left : i64]
  [right : i64])
  (:cold) : bool
  (=
    (fmt-token-end (owned_view.compiler-owned-shared-view stream) left)
    (tokens.format-token-start stream right)))

(define (fmt-parse-projection-suffix-result
  [stream : tokens.FormatTokenStream]
  [parsed : FormatParsedCst])
  (:cold) : ResultFormatParsedCst
  (match (owned_view.compiler-owned-shared-view parsed)
    [(Parsed node next)
      (let
        [dot : tokens.FormatToken (tokens.format-token-at stream next)]
        (if (and
          (> next 0)
          (= (tokens.format-token-tag dot) (tokens.fmt-tag-dot))
          (fmt-tokens-adjacent?
            (owned_view.compiler-owned-shared-view stream)
            (- next 1)
            next))
          (let
            [field-index : i64 (+ next 1)]
            [field : tokens.FormatToken
              (tokens.format-token-at stream field-index)]
            (if (and
              (=
                (tokens.format-token-tag
                  (owned_view.compiler-owned-shared-view field))
                (tokens.fmt-tag-symbol))
              (fmt-tokens-adjacent?
                (owned_view.compiler-owned-shared-view stream)
                next
                field-index))
              (fmt-parse-projection-suffix-result
                stream
                (Parsed
                  (Projection (box node) (tokens.format-token-text field))
                  (+ field-index 1)))
              (Ok parsed)))
          (Ok parsed)))]))

(define (fmt-parse-one-result [stream : tokens.FormatTokenStream] [idx : i64])
  (:cold) : ResultFormatParsedCst
  (let
    [parsed
      (try
        (fmt-parse-one-primary-result
          (owned_view.compiler-owned-shared-view stream)
          idx))]
    (fmt-parse-projection-suffix-result stream parsed)))

(define (parse-format-tokens-result [stream : tokens.FormatTokenStream])
  (:cold) : ResultFormatCst
  (let
    [parsed (try (fmt-parse-seq-result stream 0 0))]
    (match parsed
      [(ParsedList items _) (Ok (Forms (box items)))])))

(define (parse-format-source-result [src : String])
  (:cold) : ResultFormatCst
  (let
    [stream (try (tokens.format-lex-result src))]
    (parse-format-tokens-result stream)))