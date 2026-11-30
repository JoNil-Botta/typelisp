;# Declaration generators for the owned and borrowed TextBuf families.
;#
;# The two public families are emitted as one declaration splice each.  Owned
;# chunks use a typed chronological String store; borrowed chunks retain the
;# same dense committed prefix and one value-local String tail plus merge flag.
(import stdlib.byte_buf)
(import stdlib.comptime)
(import stdlib.io)
(import stdlib.string)

(unsafe
  (extern (text-buf-family-copy-bytes!
    [dst : (MutPtr u8)]
    [src : (Ptr u8)]
    [n : i64]) : unit (:symbol "tl_memcpy")))

;: Resolve an arena handle to the owner-root handle stored in its header,
;: preserving zero for the null handle.
(define (text-buf-family-arena-owner-root [handle : i64]) : i64
  (if (= handle 0)
    0
    (let
      [root : i64
        (unsafe
          (ptr-read (ptr-offset (int->ptr handle : (Ptr i64)) 5)))]
      (if (= root 0)
        handle
        root))))

;: Return the in-memory byte stride of String slots used by generated stores.
(define (text-buf-family-string-stride) : i64
  (comptime (size-of (type String))))

;; The remaining `box-get` spellings in this file occur only inside checked-in
;; quasiquoted AST templates. The published seed must be able to parse those
;; templates during the one-epoch bootstrap; rebuilt public source uses `deref`.
;: Write one typed owned String slot.  This expression macro keeps the hot
;: commit path on a direct unsafe array write without introducing a generated
;: runtime helper.
(defmacro (text-buf-owned-store-write!
  [store : comptime.Expr]
  [index : comptime.Expr]
  [entry : comptime.Expr]) : unit
  (let
    [index-name : String (comptime.syntax-name-fresh "__tl_tbf_write_index")]
    [entry-name : String (comptime.syntax-name-fresh "__tl_tbf_write_entry")]
    [index-var : comptime.Expr (comptime.expr-var index-name)]
    [entry-var : comptime.Expr (comptime.expr-var entry-name)]
    (comptime.expr-let-scope
      index-name
      index
      (comptime.expr-let-scope
        entry-name
        entry
        `(unsafe
          (ptr-write!
            (ptr-offset
              (ptr-cast
                (__tl_array-data
                  ,(comptime.expr-struct-get `(box-get ,store) "slots"))
                : (MutPtr String))
              ,index-var)
            ,entry-var))))))

;: Inline only the same-head owned-prefix commit fast path at each chunk-cons
;: call site.  All other ownership/COW recovery and allocation decisions stay
;: in the generated cold helper below.
;: The caller supplies the two helper references from its own scope.
(defmacro (text-buf-owned-store-commit!
  [store : comptime.Expr]
  [visible-count : comptime.Expr]
  [entry : comptime.Expr]
  [store-capacity : comptime.Expr]
  [commit-slow : comptime.Expr]) : comptime.Expr
  `(let
    [capacity : i64 (,store-capacity (& (box-get ,store)))]
    [current-head : i64 (tls-current-arena)]
    [prefix-available? : bool
      (and
        (= ,visible-count ,(comptime.expr-struct-get `(box-get ,store) "len"))
        (< ,visible-count capacity))]
    (if (and
      prefix-available?
      (not (= current-head 0))
      (=
        current-head
        ,(comptime.expr-struct-get `(box-get ,store) "owner-head")))
      (begin
        (stdlib.text_buf_family.text-buf-owned-store-write!
          ,store
          ,visible-count
          ,entry)
        ,(comptime.expr-struct-set
          `(box-get ,store)
          "len"
          `(+ ,visible-count 1))
        ,store)
      (,commit-slow
        ,store
        ,visible-count
        ,entry
        capacity
        current-head
        prefix-available?))))

;: Emit the complete owned TextBuf family.
;:
;: Its `char-string` and `append-char` helpers append one restricted byte;
;: see the `stdlib.text_buf` module documentation.
(defmacro (owned) : Decls
  `(begin
    (defstruct TextBufStringStore
      (slots (__tl_dyn-array String))
      (len i64)
      (owner-root i64)
      (owner-head i64))
    (defenum TextBufChunkList
      (TextBufChunkNil)
      (TextBufChunkInline String)
      (TextBufChunkDense (Box TextBufStringStore) i64))
    (defstruct TextBuf
      (chunks TextBufChunkList)
      (len i64))
    (define text-buf-ascii-printable-table : String
      " !\"#$%&'()*+,-./0123456789:;<=>?@ABCDEFGHIJKLMNOPQRSTUVWXYZ[\\]^_`abcdefghijklmnopqrstuvwxyz{|}~")
    (define (text-buf-store-string-stride) : i64
      (stdlib.text_buf_family.text-buf-family-string-stride))
    (define (text-buf-store-new) : (Box TextBufStringStore)
      (let
        [store : (Box TextBufStringStore)
          (box (TextBufStringStore (__tl_make-array String 32) 0 0 0))]
        [current-head : i64 (tls-current-arena)]
        [current-owner-root : i64
          (stdlib.text_buf_family.text-buf-family-arena-owner-root current-head)]
        ,(comptime.expr-struct-set
          `(box-get store)
          "owner-root"
          `current-owner-root)
        ,(comptime.expr-struct-set `(box-get store) "owner-head" `current-head)
        store))
    (define (text-buf-store-capacity [store : (& store TextBufStringStore)]) : i64
      (array-length store.slots))
    ;: Clone an owned chunk list into the active arena, retaining dense store
    ;: ownership metadata used by subsequent append and fork decisions.
    (define (clone-chunks [chunks : (& TextBufChunkList)]) : TextBufChunkList
      (match chunks
        [(TextBufChunkNil) TextBufChunkNil]
        [(TextBufChunkInline chunk) (TextBufChunkInline (string.copy chunk))]
        [(TextBufChunkDense store visible-count)
          (let
            [slots : (__tl_dyn-array String)
              (__tl_make-array String (array-length store.slots))]
            [committed : i64 store.len]
            [index : i64 0]
            (while (< index committed)
              (set!
                (array-ref slots index)
                (string.copy (& (array-ref store.slots index))))
              (set! index (+ index 1)))
            (TextBufChunkDense
              (box
                (TextBufStringStore
                  slots
                  committed
                  store.owner-root
                  store.owner-head))
              visible-count))]))
    ;: Clone an owned snapshot into the active arena, retaining the store's
    ;: ownership metadata used by subsequent append and fork decisions.
    (define (clone-text-buf [buf : (& TextBuf)]) : TextBuf
      (TextBuf (stdlib.text_buf.clone-chunks (& buf.chunks)) buf.len))
    ;: Allocation, growth, and prefix memcpy are cold.  The same-head commit
    ;: macro above keeps the common direct-write case inline; the generated
    ;: slow helper below reaches this routine only after that check fails.
    (define (text-buf-store-copy-and-commit
      [store : (Box TextBufStringStore)]
      [visible-count : i64]
      [entry : String]
      [capacity : i64]
      [current-owner-root : i64]
      [current-head : i64]) : (Box TextBufStringStore)
      (let
        [new-capacity : i64
          (if (< visible-count capacity)
            (if (< capacity 1)
              1
              capacity)
            (let
              [doubled : i64
                (if (< capacity 1)
                  1
                  (* capacity 2))]
              (if (< doubled (+ visible-count 1))
                (+ visible-count 1)
                doubled)))]
        [new-store : (Box TextBufStringStore)
          (box
            (TextBufStringStore
              (__tl_make-array String new-capacity)
              (+ visible-count 1)
              current-owner-root
              current-head))]
        (unsafe
          (stdlib.text_buf_family.text-buf-family-copy-bytes!
            (ptr-cast
              (__tl_array-data
                ,(comptime.expr-struct-get `(box-get new-store) "slots"))
              : (MutPtr u8))
            (ptr-cast
              (__tl_array-data
                ,(comptime.expr-struct-get `(box-get store) "slots"))
              : (Ptr u8))
            (* visible-count (stdlib.text_buf.text-buf-store-string-stride))))
        (stdlib.text_buf_family.text-buf-owned-store-write!
          new-store
          visible-count
          entry)
        new-store))
    ;: Recover same-owner-root prefix reuse on the cold path, then delegate
    ;: capacity growth and prefix copying to text-buf-store-copy-and-commit.
    (define (text-buf-store-commit-slow
      [store : (Box TextBufStringStore)]
      [visible-count : i64]
      [entry : String]
      [capacity : i64]
      [current-head : i64]
      [prefix-available? : bool]) : (Box TextBufStringStore)
      (let
        [current-owner-root : i64
          (stdlib.text_buf_family.text-buf-family-arena-owner-root current-head)]
        (if (and
          prefix-available?
          (not (= current-head 0))
          (not (= current-owner-root 0))
          (=
            current-owner-root
            ,(comptime.expr-struct-get `(box-get store) "owner-root")))
          (begin
            ,(comptime.expr-struct-set
              `(box-get store)
              "owner-head"
              `current-head)
            (stdlib.text_buf_family.text-buf-owned-store-write!
              store
              visible-count
              entry)
            ,(comptime.expr-struct-set
              `(box-get store)
              "len"
              `(+ visible-count 1))
            store)
          (stdlib.text_buf.text-buf-store-copy-and-commit
            store
            visible-count
            entry
            capacity
            current-owner-root
            current-head))))
    (define (text-buf-empty-chunks) : TextBufChunkList
      (TextBufChunkNil))
    (define (empty) : TextBuf
      (TextBuf (stdlib.text_buf.text-buf-empty-chunks) 0))
    (define (empty? [buf : (& buf TextBuf)]) : bool
      (= buf.len 0))
    (define (length [buf : (& buf TextBuf)]) : i64
      buf.len)
    (define (chunk-cons [chunk : String] [rest : TextBufChunkList]) : TextBufChunkList
      (match rest
        [(TextBufChunkNil) (TextBufChunkInline chunk)]
        [(TextBufChunkInline old)
          (let
            [store : (Box TextBufStringStore)
              (stdlib.text_buf.text-buf-store-new)]
            [with-old : (Box TextBufStringStore)
              (stdlib.text_buf_family.text-buf-owned-store-commit!
                store
                0
                old
                stdlib.text_buf.text-buf-store-capacity
                stdlib.text_buf.text-buf-store-commit-slow)]
            [with-new : (Box TextBufStringStore)
              (stdlib.text_buf_family.text-buf-owned-store-commit!
                with-old
                1
                chunk
                stdlib.text_buf.text-buf-store-capacity
                stdlib.text_buf.text-buf-store-commit-slow)]
            (TextBufChunkDense with-new 2))]
        [(TextBufChunkDense store old-count)
          (TextBufChunkDense
            (stdlib.text_buf_family.text-buf-owned-store-commit!
              store
              old-count
              chunk
              stdlib.text_buf.text-buf-store-capacity
              stdlib.text_buf.text-buf-store-commit-slow)
            (+ old-count 1))]))
    (define (append [buf : TextBuf] [chunk : String]) : TextBuf
      (let
        [chunk-len : i64 (string-length chunk)]
        (if (= chunk-len 0)
          buf
          (TextBuf
            (stdlib.text_buf.chunk-cons chunk buf.chunks)
            (+ buf.len chunk-len)))))
    ;: Return a one-byte String for `c`. A `char` is one byte, not a Unicode
    ;: scalar: only TAB, LF, CR and bytes 32-126 are admitted, and any other
    ;: byte panics with `text-buf: unsupported non-printable char`. Append
    ;: whole strings or source byte slices to keep UTF-8 text.
    (define (char-string [c : char]) : String
      (let
        [code : i64 (cast c : i64)]
        (cond
          [(= code 9) "\t"]
          [(= code 10) "\n"]
          [(= code 13) "\r"]
          [(and (>= code 32) (<= code 126))
            (string.substring text-buf-ascii-printable-table (- code 32) 1)]
          [else (io.panic "text-buf: unsupported non-printable char")])))
    ;: Append the one-byte char `c`, with `char-string`'s byte restriction and
    ;: panic.
    (define (append-char [buf : TextBuf] [c : char]) : TextBuf
      (stdlib.text_buf.append buf (stdlib.text_buf.char-string c)))
    (define (append-int [buf : TextBuf] [value : i64]) : TextBuf
      (stdlib.text_buf.append buf (string.int->string value)))
    (define (int-string [value : i64]) : String
      (string.int->string value))
    (define (chunk-list-concat
      [front : TextBufChunkList]
      [back : TextBufChunkList]) : TextBufChunkList
      (let
        [front-count : i64 (stdlib.text_buf.chunk-count (& front) 0)]
        [items : (__tl_dyn-array String) (__tl_make-array String front-count)]
        [result : TextBufChunkList back]
        [index : i64 0]
        (stdlib.text_buf.chunks-fill-array-rev
          front
          (&mut items)
          (- front-count 1))
        (while (< index front-count)
          (set!
            result
            (stdlib.text_buf.chunk-cons
              (unsafe
                (ptr-read (ptr-offset (__tl_array-data items) index)))
              result))
          (set! index (+ index 1)))
        result))
    (define (append-buffer [left : TextBuf] [right : TextBuf]) : TextBuf
      (let
        [left-len : i64 left.len]
        [right-len : i64 right.len]
        (if (= right-len 0)
          left
          (if (= left-len 0)
            right
            (TextBuf
              (stdlib.text_buf.chunk-list-concat right.chunks left.chunks)
              (+ left-len right-len))))))
    (define (chunk-count [chunks : (& chunks TextBufChunkList)] [count : i64]) : i64
      (match chunks
        [(TextBufChunkNil) count]
        [(TextBufChunkInline _) (+ count 1)]
        [(TextBufChunkDense _ visible-count) (+ count visible-count)]))
    (define (chunks-fill-array-rev
      [chunks : TextBufChunkList]
      [items : (&mut items (__tl_dyn-array String))]
      [index : i64]) : unit
      (match chunks
        [(TextBufChunkNil) unit]
        [(TextBufChunkInline chunk)
          (if (>= index 0)
            (set! (array-ref items index) chunk)
            unit)]
        [(TextBufChunkDense store visible-count)
          (let
            [cursor : i64 (- visible-count 1)]
            [out-index : i64 index]
            (while (and (>= cursor 0) (>= out-index 0))
              (set!
                (array-ref items out-index)
                (string.copy
                  (&
                    (array-ref
                      ,(comptime.expr-struct-get `(box-get store) "slots")
                      cursor))))
              (set! out-index (- out-index 1))
              (set! cursor (- cursor 1))))]))
    (unsafe
      (define (copy-chunk-into
        [chunk : (& chunk str)]
        [dst : (MutPtr u8)]
        [start : i64]) : unit
        (let
          [clen : i64 (string-length chunk)]
          [src : (Ptr u8)
            (unsafe
              (string-data chunk))]
          [words : i64 (/ clen 8)]
          [src64 : (Ptr i64)
            (unsafe
              (ptr-cast src : (Ptr i64)))]
          [dst64 : (MutPtr i64)
            (unsafe
              (ptr-cast (ptr-offset dst start) : (MutPtr i64)))]
          [w : i64 0]
          [b : i64 (* words 8)]
          (while (< w words)
            (unsafe
              (ptr-write! (ptr-offset dst64 w) (ptr-read (ptr-offset src64 w))))
            (set! w (+ w 1)))
          (while (< b clen)
            (unsafe
              (ptr-write!
                (ptr-offset dst (+ start b))
                (ptr-read (ptr-offset src b))))
            (set! b (+ b 1)))
          unit)))
    (define (render-small-chunk-limit) : i64
      16)
    (unsafe
      (define (fill-rev-into
        [chunks : TextBufChunkList]
        [dst : (MutPtr u8)]
        [pos : i64]) : unit
        (let
          [small-limit : i64 (stdlib.text_buf.render-small-chunk-limit)]
          (match chunks
            [(TextBufChunkNil) unit]
            [(TextBufChunkInline chunk)
              (let
                [clen : i64 (string-length (& chunk))]
                [start : i64 (- pos clen)]
                (if (<= clen small-limit)
                  (let
                    [src : (Ptr u8)
                      (unsafe
                        (string-data (& chunk)))]
                    [index : i64 0]
                    (while (< index clen)
                      (unsafe
                        (ptr-write!
                          (ptr-offset dst (+ start index))
                          (ptr-read (ptr-offset src index))))
                      (set! index (+ index 1)))
                    unit)
                  (unsafe
                    (stdlib.text_buf.copy-chunk-into (& chunk) dst start))))]
            [(TextBufChunkDense store visible-count)
              (let
                [slots (& ,(comptime.expr-struct-get `(box-get store) "slots"))]
                [cursor : i64 (- visible-count 1)]
                [out-pos : i64 pos]
                [byte-index : i64 0]
                (while (>= cursor 0)
                  (let
                    [chunk (& (array-ref slots cursor))]
                    [clen : i64 (string-length chunk)]
                    [start : i64 (- out-pos clen)]
                    (if (<= clen small-limit)
                      (let
                        [src : (Ptr u8)
                          (unsafe
                            (string-data chunk))]
                        (set! byte-index 0)
                        (while (< byte-index clen)
                          (unsafe
                            (ptr-write!
                              (ptr-offset dst (+ start byte-index))
                              (ptr-read (ptr-offset src byte-index))))
                          (set! byte-index (+ byte-index 1)))
                        unit)
                      (unsafe
                        (stdlib.text_buf.copy-chunk-into chunk dst start)))
                    (set! out-pos start)
                    (set! cursor (- cursor 1))))
                unit)]))))
    (define (render-chunks [chunks : TextBufChunkList] [total : i64]) : String
      (if (= total 0)
        ""
        (let
          [out : (__tl_dyn-array u8) (__tl_make-array u8 total)]
          [dst : (MutPtr u8)
            (unsafe
              (__tl_array-data out))]
          (unsafe
            (stdlib.text_buf.fill-rev-into chunks dst total))
          (unsafe
            (string-from-bytes (ptr-cast dst : (Ptr u8)) total)))))
    (define (render [buf : TextBuf]) : String
      (stdlib.text_buf.render-chunks buf.chunks buf.len))
    (define (batched-write-threshold) : i64
      1048576)
    ;: Write `chunks` in output order without copying the buffer: a chunk at
    ;: least as large as the batch threshold is written directly, and runs of
    ;: smaller chunks are coalesced into one reused batch that starts with
    ;: `capacity` bytes. Allocation stays within the batch, never the buffer's
    ;: size. The first failed write stops the walk.
    (unsafe
      (define (write-chunks
        [raw : i64]
        [chunks : (& chunks TextBufChunkList)]
        [capacity : i64]) : i64
        (match chunks
          [(TextBufChunkNil) io.io-status-ok]
          [(TextBufChunkInline chunk)
            (unsafe
              (io.file-write-status raw (byte_buf.str-as-bytes (& chunk))))]
          [(TextBufChunkDense store visible-count)
            (let
              [count : i64 visible-count]
              [limit : i64 (stdlib.text_buf.batched-write-threshold)]
              [batch : byte_buf.ByteBuf (byte_buf.with-capacity capacity)]
              [index : i64 0]
              [status : i64 io.io-status-ok]
              (while (and (= status io.io-status-ok) (< index count))
                (let
                  [chunk : (& chunks str) (& (array-ref store.slots index))]
                  [chunk-len : i64 (string-length chunk)]
                  [pending : i64 (byte_buf.len (& batch))]
                  (if (and (> pending 0) (> (+ pending chunk-len) limit))
                    (begin
                      (set!
                        status
                        (unsafe
                          (io.file-write-status
                            raw
                            (byte_buf.as-bytes (& batch)))))
                      (set! batch (byte_buf.clear! batch)))
                    unit)
                  (cond
                    [(not (= status io.io-status-ok)) unit]
                    [(>= chunk-len limit)
                      (set!
                        status
                        (unsafe
                          (io.file-write-status
                            raw
                            (byte_buf.str-as-bytes chunk))))]
                    [else
                      (set!
                        batch
                        (byte_buf.append-bytes
                          batch
                          (byte_buf.str-as-bytes chunk)))])
                  (set! index (+ index 1))))
              (if (and
                (= status io.io-status-ok)
                (> (byte_buf.len (& batch)) 0))
                (unsafe
                  (io.file-write-status raw (byte_buf.as-bytes (& batch))))
                status))])))
    (define (write-file [path : (& path str)] [buf : (& buf TextBuf)]) : i64
      (match (io.file-open path (io.OpenWriteTruncate))
        [(io.OkIoFile handle)
          (let
            [limit : i64 (stdlib.text_buf.batched-write-threshold)]
            [status : i64
              (unsafe
                (stdlib.text_buf.write-chunks
                  (io.format-writer-context-FileHandle handle)
                  (& buf.chunks)
                  (if (< buf.len limit)
                    buf.len
                    limit)))]
            [close-result : io.ResultIoUnit (io.file-close handle)]
            (if (io.result-unit-ok? close-result)
              status
              1))]
        [(io.ErrIoFile _) 1]))
    (define (clear-ref! [buf : (&mut buf TextBuf)]) : unit
      (set! buf.chunks (TextBufChunkNil))
      (set! buf.len 0))
    (define (clear [_buf : TextBuf]) : TextBuf
      (stdlib.text_buf.empty))
    (define (reset [buf : TextBuf]) : TextBuf
      (stdlib.text_buf.clear buf))))

;: Emit the complete borrowed TextBuf family.
;:
;: Its `append-char` helper appends one restricted byte; see the
;: `stdlib.text_buf` module documentation.
(defmacro (borrowed) : Decls
  `(begin
    (import stdlib.text_buf as text_buf)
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
                    (stdlib.text_buf_family.text-buf-owned-store-commit!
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
                          (stdlib.text_buf_family.text-buf-owned-store-commit!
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
                              (stdlib.text_buf_family.text-buf-owned-store-commit!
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