;; format_render_buf.tl - Shared formatter render buffer helpers.
(import stdlib.iterator)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.string)

(define (spaces [count : i64])
  (:cold) : String
  (let
    [out : String ""]
    (for [i (iterator.range 0 count)]
      (set! out (str_cat.str-cat out " " "")))
    out))

;; Flat byte buffer for the render pass. The chunk-list `TextBuf` allocates a
;; cons per appended fragment, and rendering the corpus appends roughly one
;; fragment per token plus per line break -- millions of tiny allocations. A
;; growable byte array instead copies each fragment into place with one memcpy
;; (`str-copy-bytes-into`) and materializes the result with a single
;; `string-from-bytes`, with no per-fragment allocation.
(defstruct FmtRenderBuf
  (data (__tl_dyn-array u8))
  (len i64)
  (line-comment bool))

(define (fmt-render-buf-new)
  (:cold) : FmtRenderBuf
  (FmtRenderBuf (__tl_make-array u8 1024) 0 false))

(define (fmt-render-buf-reserve [buf : (&mut buf FmtRenderBuf)] [needed : i64])
  (:cold) : unit
  (let
    [cur : (__tl_dyn-array u8) buf.data]
    [cap : i64 (array-length cur)]
    (if (<= needed cap)
      unit
      (let
        [newcap : i64 cap]
        (while (< newcap needed)
          (set! newcap (* newcap 2)))
        (let
          [bigger : (__tl_dyn-array u8) (__tl_make-array u8 newcap)]
          [n : i64 buf.len]
          (if (> n 0)
            (unsafe
              (string.str-copy-bytes-into
                (ptr-cast (__tl_array-data cur) : (Ptr u8))
                (__tl_array-data bigger)
                0
                n))
            unit)
          (set! buf.data bigger))))))

(define (fmt-render-buf-append [buf : (&mut buf FmtRenderBuf)] [s : String])
  (:cold) : unit
  (let
    [slen : i64 (string.string-length s)]
    (if (= slen 0)
      unit
      (let
        [base : i64 buf.len]
        (fmt-render-buf-reserve buf (+ base slen))
        (unsafe
          (string.str-copy-bytes-into
            (string-data (& s))
            (__tl_array-data buf.data)
            base
            slen))
        (set! buf.len (+ base slen))))))

;; A form-specific separator may already have emitted indentation or a blank
;; line. Only separators can occur between a trailing comment and its token.
(define (render-comment-into!
  [buf : (&mut FmtRenderBuf)]
  [text : String]
  [trailing : bool]
  [indent : i64]
  [col : i64])
  (:cold) : i64
  (let
    [width : i64 (string.string-length text)]
    [end : i64 buf.len]
    [out : i64 col]
    [new-line : bool false]
    (while (> end 0)
      (let
        [byte : u8 (array-ref buf.data (- end 1))]
        (if (= byte (cast '\n' : u8))
          (set! new-line true)
          (unless (= byte (cast ' ' : u8)) (break)))
        (-= end 1)))
    (if trailing
      (let
        [start : i64 end]
        (while (and
          (> start 0)
          (!= (array-ref buf.data (- start 1)) (cast '\n' : u8)))
          (-= start 1))
        (set! buf.len end)
        (fmt-render-buf-append buf " ")
        (set! out (+ (- end start) 1)))
      (when
        (and (> end 0) (not new-line))
        (set! buf.len end)
        (render-newline-into! buf indent)
        (set! out indent)))
    (fmt-render-buf-append buf text)
    (set! buf.line-comment true)
    (+ out width)))

(define (fmt-render-buf-string [buf : FmtRenderBuf])
  (:cold) : String
  (let
    [n : i64 buf.len]
    (if (= n 0)
      ""
      (unsafe
        (string-from-bytes (ptr-cast (__tl_array-data buf.data) : (Ptr u8)) n)))))

;; Append a newline plus `indent` spaces to the buffer in place.
(define (render-newline-into! [buf : (&mut buf FmtRenderBuf)] [indent : i64])
  (:cold) : unit
  (set! buf.line-comment false)
  (fmt-render-buf-append buf "\n")
  (fmt-render-buf-append buf (spaces indent)))