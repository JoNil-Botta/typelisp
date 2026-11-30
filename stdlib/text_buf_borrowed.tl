;# Borrowed text buffer companion surface.
;#
;# `TextBufBorrowed` stores `(& text str)` chunks without copying at append
;# time, plus owned chunks for explicit copy boundaries. Empty and one-chunk
;# values stay inline; dense values reuse the owned TextBufChunkList as their
;# committed prefix and carry one clone-visible String tail plus a bool merge
;# flag. Borrowed tails are String view headers retained by the lifetime
;# anchor; rendering materializes independent output bytes.
;# Rendering and `chunks-to-owned` delegate to the owned TextBuf machinery;
;# rendering materializes ordered bytes, while `chunks-to-owned` copies at the
;# explicit ownership boundary.
;#
;# This module generates the borrowed TextBuf declarations, which name the
;# owned family that `stdlib/text_buf_family.tl` generates into `stdlib.text_buf`,
;# and keeps the small inline API test surface.
;#
;# `append-char` appends one byte, not a Unicode scalar, and admits only TAB,
;# LF, CR and bytes 32-126; any other byte panics with
;# `text-buf-borrowed: unsupported non-printable char`. Append borrowed slices
;# of the source with `append-slice` to keep UTF-8 text intact; the
;# `stdlib.text_buf` module documentation covers the restriction.
;; lint-allow: unused-import
;; lint-allow: unused-import
(import stdlib.arena)
(import stdlib.string)

;; lint-allow: unused-import
(import stdlib.io)

;; lint-allow: unused-import
(import stdlib.text_buf)
(import stdlib.text_buf_family)
(cfg test (import stdlib.test))

;: Emit the complete borrowed TextBuf family.
;:
;: Its `append-char` helper appends one restricted byte; see the
;: `stdlib.text_buf` module documentation.
(defmacro (borrowed) : Decls
  `(begin
    (defenum TextBufBorrowedChunk
      (:lifetimes text)
      (TextBufBorrowedChunkBorrowed (& text str))
      (TextBufBorrowedChunkSlice (& text str) i64 i64)
      (TextBufBorrowedChunkChar char)
      (TextBufBorrowedChunkOwned String))
    ;: Every value-local tail is a declared String field.  The bool records
    ;: whether that String is a borrowed view eligible for adjacent merging;
    ;: the surrounding anchor keeps the view's source lifetime live.
    (defenum TextBufBorrowedChunkList
      (:lifetimes text)
      (TextBufBorrowedChunkNil (& text str))
      (TextBufBorrowedChunkInline (& text str) String bool)
      (TextBufBorrowedChunkDense
        (& text str)
        text_buf.TextBufChunkList
        i64
        String
        bool))
    (defenum TextBufBorrowed
      (:lifetimes text)
      (TextBufBorrowed (TextBufBorrowedChunkList text) i64))
    ;: Construct a String header over borrowed bytes.  This helper is unsafe
    ;: by design: the enclosing chunk list retains the lifetime anchor, and no
    ;: safe API exposes the returned view without that anchor.
    (unsafe
      (define (text-buf-borrowed-view
        [text : (& text str)]
        [start : i64]
        [len : i64]) : String
        (let
          [data : (Ptr u8)
            (unsafe
              (ptr-offset (string-data text) start))]
          (unsafe
            (string-from-bytes data len)))))
    ;: Address one past the last byte of a borrowed tail, for the adjacency
    ;: test that merges a new slice into the tail.
    (define (text-buf-borrowed-tail-end [tail : (& tail str)]) : i64
      (+
        (cast
          (unsafe
            (ptr->int (string-data tail)))
          : i64)
        (string-length tail)))
    (define (text-buf-borrowed-empty-owned-chunks) : text_buf.TextBufChunkList
      ,(comptime.expr-struct-get `(text_buf.empty) "chunks"))
    (define (text-buf-borrowed-empty-chunks [_text : (& text str)]) : (TextBufBorrowedChunkList
        text)
      (TextBufBorrowedChunkNil _text))
    (define (empty-like [_text : (& text str)]) : (TextBufBorrowed text)
      (TextBufBorrowed
        (stdlib.text_buf_borrowed.text-buf-borrowed-empty-chunks _text)
        0))
    (define (single [text : (& text str)]) : (TextBufBorrowed text)
      (append (empty-like text) text))
    (define (empty? [buf : (& buf (TextBufBorrowed text))]) : bool
      (match buf
        [(TextBufBorrowed _ len) (= len 0)]))
    (define (length [buf : (& buf (TextBufBorrowed text))]) : i64
      (match buf
        [(TextBufBorrowed _ len) len]))
    (define (slice-valid? [source : (& text str)] [start : i64] [len : i64]) : bool
      (let
        [n : i64 (string-length source)]
        (and (>= start 0) (>= len 0) (<= start n) (<= len (- n start)))))
    ;: Rare scalar-tail paths share this helper. The dense-prefix case uses
    ;: the same direct owned-store commit as the hot paths below; Nil/Inline
    ;: and non-dense prefixes retain the general chunk-cons fallback.
    (define (text-buf-borrowed-append-tail
      [chunks : (TextBufBorrowedChunkList text)]
      [new-tail-text : String]
      [new-tail-borrowed? : bool]) : (TextBufBorrowedChunkList text)
      (match chunks
        [(TextBufBorrowedChunkNil anchor)
          (TextBufBorrowedChunkInline anchor new-tail-text new-tail-borrowed?)]
        [(TextBufBorrowedChunkInline anchor old-tail-text _old-tail-borrowed?)
          (TextBufBorrowedChunkDense
            anchor
            (text_buf.chunk-cons
              old-tail-text
              (stdlib.text_buf_borrowed.text-buf-borrowed-empty-owned-chunks))
            1
            new-tail-text
            new-tail-borrowed?)]
        [(TextBufBorrowedChunkDense
            anchor
            prefix
            prefix-count
            old-tail-text
            _old-tail-borrowed?)
          (let
            [next-prefix : text_buf.TextBufChunkList
              (match prefix
                [(text_buf.TextBufChunkDense store visible-count)
                  (text_buf.TextBufChunkDense
                    (text_buf_family.text-buf-owned-store-commit!
                      store
                      visible-count
                      old-tail-text
                      text_buf.text-buf-store-capacity
                      text_buf.text-buf-store-commit-slow)
                    (+ visible-count 1))]
                [(text_buf.TextBufChunkInline prefix-chunk)
                  (text_buf.chunk-cons
                    old-tail-text
                    (text_buf.TextBufChunkInline prefix-chunk))]
                [(text_buf.TextBufChunkNil)
                  (text_buf.chunk-cons old-tail-text (text_buf.TextBufChunkNil))])]
            (TextBufBorrowedChunkDense
              anchor
              next-prefix
              (+ prefix-count 1)
              new-tail-text
              new-tail-borrowed?))]))
    (unsafe
      (define (append-slice-chunks
        [chunks : (TextBufBorrowedChunkList text)]
        [text : (& text str)]
        [start : i64]
        [len : i64]) : (TextBufBorrowedChunkList text)
        (let
          [new-data : i64
            (cast
              (unsafe
                (ptr->int (ptr-offset (string-data text) start)))
              : i64)]
          (match chunks
            [(TextBufBorrowedChunkNil anchor)
              (TextBufBorrowedChunkInline
                anchor
                (unsafe
                  (stdlib.text_buf_borrowed.text-buf-borrowed-view
                    text
                    start
                    len))
                true)]
            [(TextBufBorrowedChunkInline anchor old-tail old-borrowed?)
              (if (and
                old-borrowed?
                (=
                  (stdlib.text_buf_borrowed.text-buf-borrowed-tail-end
                    (& old-tail))
                  new-data))
                (TextBufBorrowedChunkInline
                  anchor
                  (unsafe
                    (string-from-bytes
                      (string-data (& old-tail))
                      (+ (string-length (& old-tail)) len)))
                  true)
                (TextBufBorrowedChunkDense
                  anchor
                  (text_buf.chunk-cons
                    old-tail
                    (stdlib.text_buf_borrowed.text-buf-borrowed-empty-owned-chunks))
                  1
                  (unsafe
                    (stdlib.text_buf_borrowed.text-buf-borrowed-view
                      text
                      start
                      len))
                  true))]
            [(TextBufBorrowedChunkDense
                anchor
                prefix
                prefix-count
                old-tail
                old-borrowed?)
              (if (and
                old-borrowed?
                (=
                  (stdlib.text_buf_borrowed.text-buf-borrowed-tail-end
                    (& old-tail))
                  new-data))
                (TextBufBorrowedChunkDense
                  anchor
                  prefix
                  prefix-count
                  (unsafe
                    (string-from-bytes
                      (string-data (& old-tail))
                      (+ (string-length (& old-tail)) len)))
                  true)
                (let
                  [next-prefix : text_buf.TextBufChunkList
                    (match prefix
                      [(text_buf.TextBufChunkDense store visible-count)
                        (text_buf.TextBufChunkDense
                          (text_buf_family.text-buf-owned-store-commit!
                            store
                            visible-count
                            old-tail
                            text_buf.text-buf-store-capacity
                            text_buf.text-buf-store-commit-slow)
                          (+ visible-count 1))]
                      [(text_buf.TextBufChunkInline prefix-chunk)
                        (text_buf.chunk-cons
                          old-tail
                          (text_buf.TextBufChunkInline prefix-chunk))]
                      [(text_buf.TextBufChunkNil)
                        (text_buf.chunk-cons
                          old-tail
                          (text_buf.TextBufChunkNil))])]
                  (TextBufBorrowedChunkDense
                    anchor
                    next-prefix
                    (+ prefix-count 1)
                    (unsafe
                      (stdlib.text_buf_borrowed.text-buf-borrowed-view
                        text
                        start
                        len))
                    true)))]))))
    ;: Unsafe validated-range fast path.  Callers must prove
    ;: 0 <= start, 0 <= len, and start + len <= string-length(text).
    (unsafe
      (define (append-slice-unchecked
        [buf : (TextBufBorrowed text)]
        [text : (& text str)]
        [start : i64]
        [len : i64]) : (TextBufBorrowed text)
        (match buf
          [(TextBufBorrowed chunks total-len)
            (TextBufBorrowed
              (unsafe
                (stdlib.text_buf_borrowed.append-slice-chunks
                  chunks
                  text
                  start
                  len))
              (+ total-len len))])))
    (define (append-slice
      [buf : (TextBufBorrowed text)]
      [text : (& text str)]
      [start : i64]
      [len : i64]) : (TextBufBorrowed text)
      (if (not (stdlib.text_buf_borrowed.slice-valid? text start len))
        (begin
          (io.panic "text-buf-borrowed: invalid slice")
          buf)
        (if (= len 0)
          buf
          (unsafe
            (stdlib.text_buf_borrowed.append-slice-unchecked buf text start len)))))
    (define (append [buf : (TextBufBorrowed text)] [text : (& text str)]) : (TextBufBorrowed
        text)
      (let
        [n : i64 (string-length text)]
        (if (= n 0)
          buf
          (unsafe
            (stdlib.text_buf_borrowed.append-slice-unchecked buf text 0 n)))))
    ;: True when `append-char` admits `c`: TAB, LF, CR or a byte in 32-126.
    (define (append-char-supported? [c : char]) : bool
      (let
        [code : i64 (cast c : i64)]
        (or (= code 9) (= code 10) (= code 13) (and (>= code 32) (<= code 126)))))
    ;: Append the one-byte char `c`. Only TAB, LF, CR and bytes 32-126 are
    ;: admitted; any other byte panics with `text-buf-borrowed: unsupported
    ;: non-printable char`. Append borrowed slices to keep UTF-8 text.
    (define (append-char [buf : (TextBufBorrowed text)] [c : char]) : (TextBufBorrowed
        text)
      (if (not (stdlib.text_buf_borrowed.append-char-supported? c))
        (begin
          (io.panic "text-buf-borrowed: unsupported non-printable char")
          buf)
        (match buf
          [(TextBufBorrowed chunks len)
            (TextBufBorrowed
              (stdlib.text_buf_borrowed.text-buf-borrowed-append-tail
                chunks
                (text_buf.char-string c)
                false)
              (+ len 1))])))
    (define (append-owned [buf : (TextBufBorrowed text)] [chunk : String]) : (TextBufBorrowed
        text)
      (let
        [chunk-len : i64 (string-length chunk)]
        (match buf
          [(TextBufBorrowed chunks len)
            (let
              [next-chunks : (TextBufBorrowedChunkList text)
                (match chunks
                  [(TextBufBorrowedChunkNil anchor)
                    (TextBufBorrowedChunkInline anchor chunk false)]
                  [(TextBufBorrowedChunkInline
                      anchor
                      old-tail
                      _old-tail-borrowed?)
                    (TextBufBorrowedChunkDense
                      anchor
                      (text_buf.chunk-cons
                        old-tail
                        (stdlib.text_buf_borrowed.text-buf-borrowed-empty-owned-chunks))
                      1
                      chunk
                      false)]
                  [(TextBufBorrowedChunkDense
                      anchor
                      prefix
                      prefix-count
                      old-tail
                      _old-tail-borrowed?)
                    (let
                      [next-prefix : text_buf.TextBufChunkList
                        (match prefix
                          [(text_buf.TextBufChunkDense store visible-count)
                            (text_buf.TextBufChunkDense
                              (text_buf_family.text-buf-owned-store-commit!
                                store
                                visible-count
                                old-tail
                                text_buf.text-buf-store-capacity
                                text_buf.text-buf-store-commit-slow)
                              (+ visible-count 1))]
                          [(text_buf.TextBufChunkInline prefix-chunk)
                            (text_buf.chunk-cons
                              old-tail
                              (text_buf.TextBufChunkInline prefix-chunk))]
                          [(text_buf.TextBufChunkNil)
                            (text_buf.chunk-cons
                              old-tail
                              (text_buf.TextBufChunkNil))])]
                      (TextBufBorrowedChunkDense
                        anchor
                        next-prefix
                        (+ prefix-count 1)
                        chunk
                        false))])]
              (TextBufBorrowed next-chunks (+ len chunk-len)))])))
    (define (append-copy [buf : (TextBufBorrowed text)] [chunk : (& chunk str)]) : (TextBufBorrowed
        text)
      (append-owned buf (string.substring chunk 0 (string-length chunk))))
    ;: Replay a dense right-hand prefix one chunk at a time.  Prefix entries
    ;: are String headers replayed without byte copies.  Only the value-local
    ;: tail carries its borrowed-view merge flag; chunks-to-owned is the actual
    ;: copy boundary.
    (define (text-buf-borrowed-append-buffer-dense
      [left : (TextBufBorrowedChunkList text)]
      [prefix : text_buf.TextBufChunkList]
      [tail-text : String]
      [tail-borrowed? : bool]) : (TextBufBorrowedChunkList text)
      (let
        [count : i64 (text_buf.chunk-count (& prefix) 0)]
        [items : (__tl_dyn-array String) (__tl_make-array String count)]
        [result : (TextBufBorrowedChunkList text) left]
        [index : i64 0]
        (text_buf.chunks-fill-array-rev prefix (&mut items) (- count 1))
        (while (< index count)
          (set!
            result
            (stdlib.text_buf_borrowed.text-buf-borrowed-append-tail
              result
              (unsafe
                (ptr-read (ptr-offset (__tl_array-data items) index)))
              false))
          (set! index (+ index 1)))
        (stdlib.text_buf_borrowed.text-buf-borrowed-append-tail
          result
          tail-text
          tail-borrowed?)))
    (define (append-buffer
      [left : (TextBufBorrowed text)]
      [right : (TextBufBorrowed text)]) : (TextBufBorrowed text)
      (match left
        [(TextBufBorrowed left-chunks left-len)
          (match right
            [(TextBufBorrowed right-chunks right-len)
              (let
                [next-chunks : (TextBufBorrowedChunkList text)
                  (match right-chunks
                    [(TextBufBorrowedChunkNil _) left-chunks]
                    [(TextBufBorrowedChunkInline _ right-tail right-borrowed?)
                      (stdlib.text_buf_borrowed.text-buf-borrowed-append-tail
                        left-chunks
                        right-tail
                        right-borrowed?)]
                    [(TextBufBorrowedChunkDense
                        _
                        right-prefix
                        _
                        right-tail
                        right-borrowed?)
                      (stdlib.text_buf_borrowed.text-buf-borrowed-append-buffer-dense
                        left-chunks
                        right-prefix
                        right-tail
                        right-borrowed?)])]
                (TextBufBorrowed next-chunks (+ left-len right-len)))])]))
    (define (chunk-string [chunk : (TextBufBorrowedChunk text)]) : String
      (match chunk
        [(TextBufBorrowedChunkBorrowed text)
          (string.substring text 0 (string-length text))]
        [(TextBufBorrowedChunkSlice text start len)
          (string.substring text start len)]
        [(TextBufBorrowedChunkChar c) (text_buf.char-string c)]
        [(TextBufBorrowedChunkOwned text) text]))
    (define (chunk-length [chunk : (TextBufBorrowedChunk text)]) : i64
      (match chunk
        [(TextBufBorrowedChunkBorrowed text) (string-length text)]
        [(TextBufBorrowedChunkSlice _ _ len) len]
        [(TextBufBorrowedChunkChar _) 1]
        [(TextBufBorrowedChunkOwned text) (string-length text)]))
    ;: Kept for compiler_backend.tl's byte-copy helper call site.
    (unsafe
      (define (copy-byte-range-into
        [src : (Ptr u8)]
        [src-start : i64]
        [clen : i64]
        [dst : (MutPtr u8)]
        [dst-start : i64]) : unit
        (let
          [base : (Ptr u8)
            (unsafe
              (ptr-offset src src-start))]
          [words : i64 (/ clen 8)]
          [src64 : (Ptr i64)
            (unsafe
              (ptr-cast base : (Ptr i64)))]
          [dst64 : (MutPtr i64)
            (unsafe
              (ptr-cast (ptr-offset dst dst-start) : (MutPtr i64)))]
          [w : i64 0]
          [b : i64 (* words 8)]
          (while (< w words)
            (unsafe
              (ptr-write! (ptr-offset dst64 w) (ptr-read (ptr-offset src64 w))))
            (set! w (+ w 1)))
          (while (< b clen)
            (unsafe
              (ptr-write!
                (ptr-offset dst (+ dst-start b))
                (ptr-read (ptr-offset base b))))
            (set! b (+ b 1)))
          unit)))
    (define (text-buf-borrowed-copy-string [text : String]) : String
      (string.substring (& text) 0 (string-length text)))
    (define (text-buf-borrowed-copy-prefix [prefix : text_buf.TextBufChunkList]) : text_buf.TextBufChunkList
      (let
        [count : i64 (text_buf.chunk-count (& prefix) 0)]
        [items : (__tl_dyn-array String) (__tl_make-array String count)]
        [owned : text_buf.TextBufChunkList
          (stdlib.text_buf_borrowed.text-buf-borrowed-empty-owned-chunks)]
        [index : i64 0]
        (text_buf.chunks-fill-array-rev prefix (&mut items) (- count 1))
        (while (< index count)
          (let
            [entry : String
              (unsafe
                (ptr-read (ptr-offset (__tl_array-data items) index)))]
            (set!
              owned
              (text_buf.chunk-cons
                (stdlib.text_buf_borrowed.text-buf-borrowed-copy-string entry)
                owned))
            (set! index (+ index 1))))
        owned))
    (define (text-buf-borrowed-render-chunks
      [chunks : (TextBufBorrowedChunkList text)]) : text_buf.TextBufChunkList
      (match chunks
        [(TextBufBorrowedChunkNil _)
          (stdlib.text_buf_borrowed.text-buf-borrowed-empty-owned-chunks)]
        [(TextBufBorrowedChunkInline _ tail-text _tail-borrowed?)
          (text_buf.chunk-cons
            tail-text
            (stdlib.text_buf_borrowed.text-buf-borrowed-empty-owned-chunks))]
        [(TextBufBorrowedChunkDense _ prefix _ tail-text _tail-borrowed?)
          (text_buf.chunk-cons tail-text prefix)]))
    ;: Explicit ownership boundary: copy every committed String (borrowed
    ;: views included) and the value-local tail before returning a TextBuf list.
    (define (chunks-to-owned [chunks : (TextBufBorrowedChunkList text)]) : text_buf.TextBufChunkList
      (match chunks
        [(TextBufBorrowedChunkNil _)
          (stdlib.text_buf_borrowed.text-buf-borrowed-empty-owned-chunks)]
        [(TextBufBorrowedChunkInline _ tail-text _tail-borrowed?)
          (text_buf.chunk-cons
            (stdlib.text_buf_borrowed.text-buf-borrowed-copy-string tail-text)
            (stdlib.text_buf_borrowed.text-buf-borrowed-empty-owned-chunks))]
        [(TextBufBorrowedChunkDense _ prefix _ tail-text _tail-borrowed?)
          (text_buf.chunk-cons
            (stdlib.text_buf_borrowed.text-buf-borrowed-copy-string tail-text)
            (stdlib.text_buf_borrowed.text-buf-borrowed-copy-prefix prefix))]))
    (define (chunks-count
      [chunks : (& chunks (TextBufBorrowedChunkList text))]
      [count : i64]) : i64
      (match chunks
        [(TextBufBorrowedChunkNil _) count]
        [(TextBufBorrowedChunkInline _ _ _) (+ count 1)]
        [(TextBufBorrowedChunkDense _ _ prefix-count _ _)
          (+ count (+ prefix-count 1))]))
    (define (chunk-count [buf : (& buf (TextBufBorrowed text))]) : i64
      (match buf
        [(TextBufBorrowed chunks _)
          (stdlib.text_buf_borrowed.chunks-count chunks 0)]))
    (define (text-buf-borrowed-render-list
      [chunks : (TextBufBorrowedChunkList text)]
      [total : i64]) : String
      (text_buf.render-chunks
        (stdlib.text_buf_borrowed.text-buf-borrowed-render-chunks chunks)
        total))
    ;: Clone a borrowed buffer snapshot into independent storage while keeping
    ;: its source lifetime anchor.
    (define (clone-text-buf-borrowed-chunks
      [chunks : (& chunks (TextBufBorrowedChunkList text))]) : (TextBufBorrowedChunkList
        text)
      (match chunks
        [(TextBufBorrowedChunkNil anchor) (TextBufBorrowedChunkNil anchor)]
        [(TextBufBorrowedChunkInline anchor tail-text _tail-borrowed?)
          (TextBufBorrowedChunkInline anchor (string.copy tail-text) false)]
        [(TextBufBorrowedChunkDense
            anchor
            prefix
            prefix-count
            tail-text
            _tail-borrowed?)
          (TextBufBorrowedChunkDense
            anchor
            (text_buf.clone-chunks prefix)
            prefix-count
            (string.copy tail-text)
            false)]))
    (define (clone-text-buf-borrowed [buf : (& buf (TextBufBorrowed text))]) : (TextBufBorrowed
        text)
      (match buf
        [(TextBufBorrowed chunks total-len)
          (TextBufBorrowed
            (stdlib.text_buf_borrowed.clone-text-buf-borrowed-chunks chunks)
            total-len)]))
    (define (render [buf : (TextBufBorrowed text)]) : String
      (match buf
        [(TextBufBorrowed chunks total-len)
          (stdlib.text_buf_borrowed.text-buf-borrowed-render-list
            chunks
            total-len)]))))

;# Emit the complete borrowed family in one declaration splice.
(borrowed)

;: Inline test helper that forces a borrowed text buffer test failure.
(define (test-fail) : unit
  (/ 1 0)
  unit)

;: Inline test helper that exercises borrowed text buffer rendering.
(define (test-render [text : (& text str)] [chunk : (& chunk str)]) : String
  (let
    [left : (TextBufBorrowed text) (append-owned (single text) "-")]
    [right : (TextBufBorrowed text) (append (empty-like text) text)]
    [joined : (TextBufBorrowed text) (append-buffer left right)]
    [copied : (TextBufBorrowed text) (append-copy joined chunk)]
    (render copied)))

;: Inline test helper: two adjacent slices of `source` merged into one tail.
(cfg
  test
  (define (test-sliced-one [source : (& text str)]) : (TextBufBorrowed text)
    (append-slice (append-slice (empty-like source) source 3 0) source 0 6)))

;: Inline test helper: `test-sliced-one` extended over the rest of `source`.
(cfg
  test
  (define (test-sliced-two [source : (& text str)]) : (TextBufBorrowed text)
    (append-slice (test-sliced-one source) source 6 4)))

;: Inline test helper: a sliced buffer joined with a sliced, owned and char
;: tail buffer.
(cfg
  test
  (define (test-mixed-joined [source : (& text str)]) : (TextBufBorrowed text)
    (append-buffer
      (append-slice (empty-like source) source 0 2)
      (append-char
        (append-owned (append-slice (empty-like source) source 2 1) "-")
        '!'))))

(test
  text-buf-borrowed-api
  (let
    [text : String "alpha"]
    [chunk : String "tail"]
    [empty : (TextBufBorrowed text) (empty-like (& text))]
    [rendered : String (test-render text chunk)]
    [sliced-source : String "alpha\nbeta"]
    [sliced-zero : (TextBufBorrowed sliced-source)
      (append-slice (empty-like (& sliced-source)) (& sliced-source) 3 0)]
    [sliced-two : (TextBufBorrowed sliced-source)
      (test-sliced-two (& sliced-source))]
    [mixed : (TextBufBorrowed sliced-source)
      (append-char (append-owned (test-sliced-two (& sliced-source)) "-") '!')]
    [mixed-count : i64 (chunk-count mixed)]
    [mixed-rendered : String (render mixed)]
    (test.assert-true (empty? empty) "text-buf-borrowed-api: (empty? empty)")
    (test.assert-true
      (= (length empty) 0)
      "text-buf-borrowed-api: (= (length empty) 0)")
    (test.assert-true
      (string.eq rendered "alpha-alphatail")
      "text-buf-borrowed-api: (string.eq rendered \"alpha-alphatail\")")
    (test.assert-true
      (= (chunk-count sliced-zero) 0)
      "text-buf-borrowed-api: (= (chunk-count sliced-zero) 0)")
    (test.assert-true
      (= (chunk-count sliced-two) 1)
      "text-buf-borrowed-api: (= (chunk-count sliced-two) 1)")
    (test.assert-true
      (= (length sliced-two) (string-length sliced-source))
      "text-buf-borrowed-api: (= (length sliced-two) (string-length sliced-source))")
    (test.assert-true
      (string.eq (render sliced-two) sliced-source)
      "text-buf-borrowed-api: (string.eq (render sliced-two) sliced-source)")
    (test.assert-true
      (string.eq (render (test-sliced-one (& sliced-source))) "alpha\n")
      "text-buf-borrowed-api: (string.eq (render sliced-one) \"alpha\\n\")")
    (test.assert-true
      (= mixed-count 3)
      "text-buf-borrowed-api: (= (chunk-count mixed) 3)")
    (test.assert-true
      (string.eq mixed-rendered "alpha\nbeta-!")
      "text-buf-borrowed-api: (string.eq mixed-rendered \"alpha\\nbeta-!\")")
    (let
      [many-source : String "x"]
      [many : (TextBufBorrowed many-source) (empty-like (& many-source))]
      [many-index : i64 0]
      (while (< many-index 40)
        (set! many (append many (& many-source)))
        (set! many-index (+ many-index 1)))
      (test.assert-true
        (= (chunk-count many) 40)
        "text-buf-borrowed-api: (= (chunk-count many) 40)")
      (test.assert-true
        (= (length many) 40)
        "text-buf-borrowed-api: (= (length many) 40)")
      (test.assert-true
        (string.eq (render many) "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx")
        "text-buf-borrowed-api: (string.eq (render many) \"xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx..."))
    (let
      [branch-source : String "branch"]
      [branch-base : (TextBufBorrowed branch-source)
        (empty-like (& branch-source))]
      [branch-left : (TextBufBorrowed branch-source)
        (append-char (empty-like (& branch-source)) '!')]
      [branch-right : (TextBufBorrowed branch-source)
        (append-owned (empty-like (& branch-source)) "?")]
      (test.assert-true
        (= (chunk-count branch-base) 0)
        "text-buf-borrowed-api: (= (chunk-count branch-base) 0)")
      (test.assert-true
        (string.eq (render branch-left) "!")
        "text-buf-borrowed-api: (string.eq (render branch-left) \"!\")")
      (test.assert-true
        (string.eq (render branch-right) "?")
        "text-buf-borrowed-api: (string.eq (render branch-right) \"?\")"))
    (let
      [mixed-source : String "abc"]
      [owned-rendered : String
        (match (test-mixed-joined (& mixed-source))
          [(TextBufBorrowed joined-chunks joined-len)
            (let
              [owned : text_buf.TextBuf
                (text_buf.TextBuf (chunks-to-owned joined-chunks) joined-len)]
              (text_buf.render owned))])]
      [joined-rendered : String (render (test-mixed-joined (& mixed-source)))]
      (test.assert-true
        (string.eq joined-rendered "abc-!")
        "text-buf-borrowed-api: (string.eq (render joined) \"abc-!\")")
      (test.assert-true
        (string.eq owned-rendered joined-rendered)
        "text-buf-borrowed-api: (string.eq owned-rendered (render joined))"))))