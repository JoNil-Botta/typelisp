;# Declaration generator for the owned TextBuf family.
;#
;# The family is emitted as one declaration splice. Owned chunks use a typed
;# chronological String store. `stdlib.text_buf_borrowed` emits the borrowed
;# family, which retains the same dense committed prefix and one value-local
;# String tail plus merge flag.
(import stdlib.byte_buf)
(import stdlib.checked_size)
(import stdlib.comptime)
(import stdlib.io)
(import stdlib.string)

(unsafe
  (extern (text-buf-family-copy-bytes!
    [dst : (MutPtr u8)]
    [src : (Ptr u8)]
    [n : i64]) : unit (:symbol "tl_memcpy")))

;: Resolve an arena handle to the owner-root handle stored in its header,
;: preserving zero for the null handle. `handle` must be zero or a live arena
;: handle, such as `tls-current-arena` returns: its header is read directly.
(unsafe
  (define (text-buf-family-arena-owner-root [handle : i64]) : i64
    (if (= handle 0)
      0
      (let
        [root : i64
          (unsafe
            (ptr-read (ptr-offset (int->ptr handle : (Ptr i64)) 5)))]
        (if (= root 0)
          handle
          root)))))

;: Return the in-memory byte stride of String slots used by generated stores.
(define (text-buf-family-string-stride) : i64
  (comptime (size-of (type String))))

;: Existing runtime abort ABI: writes the message to stderr and exits 134
;: without reaching stdlib.io's descriptor writer.
(extern (text-buf-family-abort [message : String]) : never (:symbol "tl_abort_string"))

;: Abort for a dense chunk count beyond its store's slots. Shared and cold so
;: each generated check stays one call.
(define (text-buf-family-count-overrun)
  (:cold) : never
  (text-buf-family-abort "text-buf: chunk count exceeds its store\n"))

;: Abort for a length that does not match the chunks' text. Shared and cold
;: like `text-buf-family-count-overrun`.
(define (text-buf-family-length-mismatch)
  (:cold) : never
  (text-buf-family-abort "text-buf: length does not match its chunks\n"))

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
      (,commit-slow ,store ,visible-count ,entry capacity))))

;: Emit the complete owned TextBuf family.
;:
;: Its `char-string` and `append-char` helpers append one restricted byte;
;: see the `stdlib.text_buf` module documentation.
(defmacro (owned) : Decls
  `(begin
    (defstruct TextBufStringStore
      (slots (__tl_dyn-array String))
      (len i64 (:opaque))
      (owner-root i64 (:opaque))
      (owner-head i64 (:opaque)))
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
          (unsafe
            (stdlib.text_buf_family.text-buf-family-arena-owner-root
              current-head))]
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
    ;: The new store is owned by the active arena.
    (define (text-buf-store-copy-and-commit
      [store : (Box TextBufStringStore)]
      [visible-count : i64]
      [entry : String]
      [capacity : i64]) : (Box TextBufStringStore)
      (let
        [current-head : i64 (tls-current-arena)]
        [current-owner-root : i64
          (unsafe
            (stdlib.text_buf_family.text-buf-family-arena-owner-root
              current-head))]
        ;; The chunk list's count is caller data: bound the prefix copy by the
        ;; store's own slots.
        [_
          (if (or
            (< visible-count 0)
            (>
              visible-count
              (stdlib.text_buf.text-buf-store-capacity (& (box-get store)))))
            (stdlib.text_buf_family.text-buf-family-count-overrun)
            unit)]
        [next-count : i64 (stdlib.checked_size.add visible-count 1)]
        [new-capacity : i64
          (if (< visible-count capacity)
            (if (< capacity 1)
              1
              capacity)
            (let
              [doubled : i64
                (if (< capacity 1)
                  1
                  (stdlib.checked_size.add capacity capacity))]
              (if (< doubled next-count)
                next-count
                doubled)))]
        [new-store : (Box TextBufStringStore)
          (box
            (TextBufStringStore
              (__tl_make-array String new-capacity)
              next-count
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
    ;: The count is checked against the store, and the arena is the active one.
    (define (text-buf-store-commit-slow
      [store : (Box TextBufStringStore)]
      [visible-count : i64]
      [entry : String]
      [capacity : i64]) : (Box TextBufStringStore)
      (let
        [current-head : i64 (tls-current-arena)]
        [current-owner-root : i64
          (unsafe
            (stdlib.text_buf_family.text-buf-family-arena-owner-root
              current-head))]
        (if (and
          (= visible-count ,(comptime.expr-struct-get `(box-get store) "len"))
          (<
            visible-count
            (stdlib.text_buf.text-buf-store-capacity (& (box-get store))))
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
            capacity))))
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
        [total-len : i64 (+ buf.len chunk-len)]
        ;; Both lengths are non-negative, so an overflow wraps negative; check
        ;; before chunk-cons writes the shared store.
        (if (< total-len 0)
          (stdlib.checked_size.overflow)
          (if (= chunk-len 0)
            buf
            (TextBuf (stdlib.text_buf.chunk-cons chunk buf.chunks) total-len)))))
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
        [total-len : i64 (+ left-len right-len)]
        ;; Non-negative lengths: an overflow wraps negative before any write.
        (if (< total-len 0)
          (stdlib.checked_size.overflow)
          (if (= right-len 0)
            left
            (if (= left-len 0)
              right
              (TextBuf
                (stdlib.text_buf.chunk-list-concat right.chunks left.chunks)
                total-len))))))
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
    ;: Copy `chunks` backwards so they end at `dst + pos`, and return the
    ;: start of the copied text. A chunk that would start before `dst`
    ;: panics before it is written, so a forged length cannot underflow.
    (unsafe
      (define (fill-rev-into
        [chunks : TextBufChunkList]
        [dst : (MutPtr u8)]
        [pos : i64]) : i64
        (let
          [small-limit : i64 (stdlib.text_buf.render-small-chunk-limit)]
          (match chunks
            [(TextBufChunkNil) pos]
            [(TextBufChunkInline chunk)
              (let
                [clen : i64 (string-length (& chunk))]
                [start : i64 (stdlib.text_buf.text-buf-render-start pos clen)]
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
                    (stdlib.text_buf.copy-chunk-into (& chunk) dst start)))
                start)]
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
                    [start : i64
                      (stdlib.text_buf.text-buf-render-start out-pos clen)]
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
                out-pos)]))))
    ;: Start of a `clen`-byte chunk that ends at `pos`; panics when the chunk
    ;: does not fit, as for a length smaller than the chunks' text.
    (define (text-buf-render-start [pos : i64] [clen : i64]) : i64
      (if (> clen pos)
        (stdlib.text_buf_family.text-buf-family-length-mismatch)
        (- pos clen)))
    ;: Render `chunks` into exactly `total` bytes. The total is caller data:
    ;: the copy is bounded by it and must fill it exactly.
    (define (render-chunks [chunks : TextBufChunkList] [total : i64]) : String
      (if (= total 0)
        ""
        (let
          [out : (__tl_dyn-array u8) (__tl_make-array u8 total)]
          [dst : (MutPtr u8)
            (unsafe
              (__tl_array-data out))]
          (if (=
            (unsafe
              (stdlib.text_buf.fill-rev-into chunks dst total))
            0)
            (unsafe
              (string-from-bytes (ptr-cast dst : (Ptr u8)) total))
            (stdlib.text_buf_family.text-buf-family-length-mismatch)))))
    (define (render [buf : TextBuf]) : String
      (stdlib.text_buf.render-chunks buf.chunks buf.len))
    (define (batched-write-threshold) : i64
      1048576)
    ;: Write `chunks` in output order without copying the buffer: a chunk at
    ;: least as large as the batch threshold is written directly, and runs of
    ;: smaller chunks are coalesced into one reused batch that starts with
    ;: `capacity` bytes. Allocation stays within the batch, never the buffer's
    ;: size. The first failed write stops the walk.
    (define (write-chunks
      [file : (& file io.FileHandle)]
      [chunks : (& chunks TextBufChunkList)]
      [capacity : i64]) : i64
      (match chunks
        [(TextBufChunkNil) io.io-status-ok]
        [(TextBufChunkInline chunk)
          (io.file-write-handle-status file (byte_buf.str-as-bytes (& chunk)))]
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
                      (io.file-write-handle-status
                        file
                        (byte_buf.as-bytes (& batch))))
                    (set! batch (byte_buf.clear! batch)))
                  unit)
                (cond
                  [(not (= status io.io-status-ok)) unit]
                  [(>= chunk-len limit)
                    (set!
                      status
                      (io.file-write-handle-status
                        file
                        (byte_buf.str-as-bytes chunk)))]
                  [else
                    (set!
                      batch
                      (byte_buf.append-bytes
                        batch
                        (byte_buf.str-as-bytes chunk)))])
                (set! index (+ index 1))))
            (if (and (= status io.io-status-ok) (> (byte_buf.len (& batch)) 0))
              (io.file-write-handle-status file (byte_buf.as-bytes (& batch)))
              status))]))
    (define (write-file [path : (& path str)] [buf : (& buf TextBuf)]) : i64
      (match (io.file-open path (io.OpenWriteTruncate))
        [(io.OkIoFile handle)
          (let
            [limit : i64 (stdlib.text_buf.batched-write-threshold)]
            [status : i64
              (stdlib.text_buf.write-chunks
                (& handle)
                (& buf.chunks)
                (if (< buf.len limit)
                  buf.len
                  limit))]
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