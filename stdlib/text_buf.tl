;# Arena-aware text buffer utilities for incremental string construction.
;#
;# `TextBuf` is a byte-oriented text builder backed by persistent snapshots.
;# Empty and one-chunk values stay inline; later appends use chronological
;# String prefixes with copy-on-write snapshots. Mutable `append!` helpers
;# update a latest snapshot in place, and `render` is the single operation
;# that materializes an owned `String` in the active arena.
;#
;# The owned and borrowed TextBuf declaration bodies are generated from
;# `stdlib/text_buf_family.tl`. This module keeps the owned compatibility
;# namespace and the public mutable macro shims; the borrowed-chunk companion
;# surface lives in `stdlib/text_buf_borrowed.tl`.
;#
;# Usage: `(import stdlib.text_buf)`
;#
;# ```typelisp
;# (import stdlib.text_buf)
;# (import stdlib.string)
;# (define (main) : i64
;#   (let [buf : text_buf.TextBuf
;#     (text_buf.append-int
;#       (text_buf.append (text_buf.empty) "n=")
;#       7)]
;#     (if (string.eq (text_buf.render buf) "n=7") 42 1)))
;# ```
;#
;# The buffer and rendered strings allocate in the active arena: the default
;# program-lifetime arena outside `(with-arena ...)`, or the scoped arena inside
;# one.
;#
;# ## Char helpers append one restricted byte
;#
;# A `char` is one byte, not a Unicode scalar. The char helpers `char-string`,
;# `append-char` and `append-char!`, and the borrowed family's `append-char`,
;# admit only TAB, LF, CR and the printable ASCII bytes 32-126. Any other byte
;# panics with `text-buf: unsupported non-printable char` (the borrowed family
;# reports `text-buf-borrowed: unsupported non-printable char`). They are not a
;# general byte builder: forwarding UTF-8 text one `string.char-at` byte at a
;# time aborts at the first non-ASCII byte.
;#
;# To keep UTF-8 text intact, append whole strings or byte slices of the
;# source instead. In `"Mönster"`, bytes 1 and 2 spell `ö`:
;#
;# ```typelisp
;# (import stdlib.text_buf)
;# (import stdlib.string)
;# (define (main) : i64
;#   (let [source : String "Mönster"] [buf : text_buf.TextBuf (text_buf.empty)]
;#     (text_buf.append! buf (string.substring (& source) 1 2))
;#     (text_buf.append-char! buf '!')
;#     (if (string.eq (text_buf.render buf) "ö!") 42 1)))
;# ```
;; lint-allow: unused-import
;; lint-allow: unused-import
(import stdlib.arena)

;; lint-allow: unused-import
(import stdlib.byte_buf)
(import stdlib.format_writer_core)
(import stdlib.comptime)

;; lint-allow: unused-import
(import stdlib.io)
(import stdlib.string)
(import stdlib.text_buf_family)

;# Emit the complete owned family in one declaration splice.
(text_buf_family.owned)

;: Number of committed slots in a dense store.
(define (text-buf-store-committed [store : (& store TextBufStringStore)]) : i64
  store.len)

;: True when two stores record the same arena owner root and head.
(define (text-buf-store-same-owner?
  [left : (& left TextBufStringStore)]
  [right : (& right TextBufStringStore)]) : bool
  (and
    (= left.owner-root right.owner-root)
    (= left.owner-head right.owner-head)))

;: Mutably append `chunk` to the owned `buf` place without rendering its prefix.
(defmacro (append! [buf : comptime.Expr] [chunk : String]) : unit
  `(let
    [text-buf-append-chunk : String ,chunk]
    (set! ,buf (append ,buf text-buf-append-chunk))))

;: Mutably append the one-byte char `c` to `buf`.
;:
;: Like `char-string`, this admits only TAB, LF, CR and bytes 32-126 and panics
;: with `text-buf: unsupported non-printable char` for any other byte. Append
;: whole strings or source byte slices with `append!` to keep UTF-8 text.
(defmacro (append-char! [buf : comptime.Expr] [c : char]) : unit
  `(append! ,buf (char-string ,c)))

;: Mutably append the decimal text for `value` to `buf`.
(defmacro (append-int! [buf : comptime.Expr] [value : i64]) : unit
  `(append! ,buf (int-string ,value)))

;: Mutably clear the owned `buf` place, leaving it ready for reuse.
(defmacro (clear! [buf : comptime.Expr]) : unit
  `(clear-ref! (&mut ,buf)))

;: Mutably reset `buf`, leaving it ready for reuse.
(defmacro (reset! [buf : comptime.Expr]) : unit
  `(clear-ref! (&mut ,buf)))

;: Place one TextBuf in fixed caller-owned storage for formatter registration.
;:
;: TextBuf retains chunks, so this adapter copies each callback range into the
;: active arena. It never constructs the final combined text; `render` remains
;: the explicit materialization boundary.
(define (format-writer-cell [buf : TextBuf]) : (Array TextBuf 1)
  (array buf))

;: Append one bounded callback value to the TextBuf stored at raw `address`.
;:
;: The address must name a live, exclusively leased TextBuf cell.
(unsafe
  (define (format-write-raw [address : i64] [data : String]) : i64
    (let
      [count : i64 (string.string-length (& data))]
      [slot : (MutPtr TextBuf)
        (unsafe
          (int->ptr (cast address : u64) : (MutPtr TextBuf)))]
      [buf : TextBuf
        (unsafe
          (ptr-read (ptr-cast slot : (Ptr TextBuf))))]
      [storage : (MutPtr u8) (string.string-runtime-alloc count)]
      [chunk : String
        (begin
          (unsafe
            (string.str-copy-bytes-into (string-data (& data)) storage 0 count))
          (unsafe
            (string-from-bytes (ptr-cast storage : (Ptr u8)) count)))]
      [next : TextBuf (append buf chunk)]
      (unsafe
        (ptr-write! slot next))
      0)))

;: Validate and lease one TextBuf writer capability before raw cell access.
;: This ordinary safe function may be retained as a formatter callback.
(define (format-write-capability [context : i64] [data : String]) : i64
  (let
    [address : i64
      (unsafe
        (format_writer_core.format-writer-acquire-address
          context
          (format_writer_core.format-writer-key TextBuf)))]
    (if (= address 0)
      format_writer_core.invalid-context-status
      (let
        [status : i64
          (unsafe
            (format-write-raw address data))]
        (unsafe
          (format_writer_core.format-writer-release context))
        status))))

(test
  text-buf-scoped-arena-render-policy
  (let
    [program-buf : TextBuf
      (stdlib.text_buf.append (stdlib.text_buf.empty) "scoped")]
    (with-arena
      outer
      (with-arena
        inner
        (let
          [rendered : String (stdlib.text_buf.render program-buf)]
          [expected : String "scoped"]
          (test.assert-true
            (string.eq (& rendered) (& expected))
            "text-buf-scoped-arena-render-policy: (string.eq (& rendered) (& expected))"))))))

;; Inline test coverage.
(cfg test (import stdlib.test))

(cfg
  test
  (define (text-buf-test-assert-text-buf
    [buf : TextBuf]
    [expected : String]
    [message : String]) : unit
    (let
      [actual-length : i64 buf.len]
      [expected-length : i64 (string-length expected)]
      (test.assert-i64-eq
        actual-length
        expected-length
        (string.copy (& message)))
      (test.assert-owned-string-eq
        (stdlib.text_buf.render buf)
        expected
        message))))

(cfg
  test
  (test
    text-buf-api
    (let
      [empty-buf : TextBuf (stdlib.text_buf.empty)]
      (test.assert-true
        (stdlib.text_buf.empty? (& empty-buf))
        "empty buffer predicate"))
    (stdlib.text_buf.text-buf-test-assert-text-buf
      (stdlib.text_buf.empty)
      ""
      "empty buffer renders empty")
    (stdlib.text_buf.text-buf-test-assert-text-buf
      (stdlib.text_buf.append
        (stdlib.text_buf.append
          (stdlib.text_buf.append (stdlib.text_buf.empty) "alpha")
          " ")
        "beta")
      "alpha beta"
      "append order")
    (let
      [buf : TextBuf (stdlib.text_buf.empty)]
      (stdlib.text_buf.append! buf "")
      (stdlib.text_buf.text-buf-test-assert-text-buf
        (clone-text-buf (& buf))
        ""
        "mutable empty append leaves buffer empty")
      (stdlib.text_buf.append! buf "alpha")
      (stdlib.text_buf.append! buf "")
      (stdlib.text_buf.append! buf " beta")
      (stdlib.text_buf.text-buf-test-assert-text-buf
        (clone-text-buf (& buf))
        "alpha beta"
        "mutable append order"))
    (let
      [buf : TextBuf (stdlib.text_buf.empty)]
      [i : i64 0]
      (while (< i 6)
        (set! buf (stdlib.text_buf.append buf "ha"))
        (set! i (+ i 1)))
      (stdlib.text_buf.text-buf-test-assert-text-buf
        buf
        "hahahahahaha"
        "repeated append"))
    (let
      [buf : TextBuf (stdlib.text_buf.empty)]
      [i : i64 0]
      (while (< i 6)
        (stdlib.text_buf.append! buf "ha")
        (set! i (+ i 1)))
      (stdlib.text_buf.text-buf-test-assert-text-buf
        buf
        "hahahahahaha"
        "mutable repeated append"))
    (let
      [buf : TextBuf (stdlib.text_buf.empty)]
      [i : i64 0]
      (while (< i 40)
        (set! buf (stdlib.text_buf.append buf "x"))
        (set! i (+ i 1)))
      (stdlib.text_buf.text-buf-test-assert-text-buf
        (clone-text-buf (& buf))
        "xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"
        "dense chunk order crosses capacity boundary")
      (test.assert-i64-eq
        (stdlib.text_buf.chunk-count buf.chunks 0)
        40
        "dense chunk count crosses capacity boundary"))
    (let
      [base : TextBuf (stdlib.text_buf.append (stdlib.text_buf.empty) "base")]
      [left : TextBuf
        (stdlib.text_buf.append (clone-text-buf (& base)) "-left")]
      [right : TextBuf
        (stdlib.text_buf.append (clone-text-buf (& base)) "-right")]
      (stdlib.text_buf.text-buf-test-assert-text-buf
        base
        "base"
        "functional base snapshot remains unchanged")
      (stdlib.text_buf.text-buf-test-assert-text-buf
        left
        "base-left"
        "functional left branch remains independent")
      (stdlib.text_buf.text-buf-test-assert-text-buf
        right
        "base-right"
        "functional right branch remains independent"))
    (let
      [base : TextBuf (stdlib.text_buf.empty)]
      [i : i64 0]
      (while (< i 32)
        (set! base (stdlib.text_buf.append base "o"))
        (set! i (+ i 1)))
      (let
        [outer-arena (arena.make)]
        [child-ok : bool
          (with-escape
            outer-arena
            (let
              [child : TextBuf
                (stdlib.text_buf.append (clone-text-buf (& base)) "-inner")]
              (string.eq
                (stdlib.text_buf.render child)
                "oooooooooooooooooooooooooooooooo-inner")))]
        [sibling-ok : bool
          (with-escape
            outer-arena
            (let
              [sibling : TextBuf
                (stdlib.text_buf.append (clone-text-buf (& base)) "-sibling")]
              (string.eq
                (stdlib.text_buf.render sibling)
                "oooooooooooooooooooooooooooooooo-sibling")))]
        (test.assert-true child-ok "nested arena child growth renders")
        (test.assert-true
          sibling-ok
          "nested arena retained snapshot growth renders")))
    (stdlib.text_buf.text-buf-test-assert-text-buf
      (stdlib.text_buf.append
        (stdlib.text_buf.append
          (stdlib.text_buf.append
            (stdlib.text_buf.append (stdlib.text_buf.empty) "0123456789abcdefg")
            "a")
          "b")
        "0123456789abcdefg")
      "0123456789abcdefgab0123456789abcdefg"
      "mixed small and large chunks")
    (stdlib.text_buf.text-buf-test-assert-text-buf
      (stdlib.text_buf.append-int
        (stdlib.text_buf.append-char
          (stdlib.text_buf.append-char
            (stdlib.text_buf.append (stdlib.text_buf.empty) "A")
            '\n')
          '\t')
        -12)
      "A\n\t-12"
      "char and int append")
    (let
      [buf : TextBuf (stdlib.text_buf.empty)]
      (stdlib.text_buf.append! buf "A")
      (stdlib.text_buf.append-char! buf '\n')
      (stdlib.text_buf.append-char! buf '\t')
      (stdlib.text_buf.append-int! buf (cast -12 : i64))
      (stdlib.text_buf.text-buf-test-assert-text-buf
        buf
        "A\n\t-12"
        "mutable char and int append"))
    (let
      [left : TextBuf
        (stdlib.text_buf.append
          (stdlib.text_buf.append (stdlib.text_buf.empty) "left")
          "-")]
      [right : TextBuf
        (stdlib.text_buf.append
          (stdlib.text_buf.append (stdlib.text_buf.empty) "right")
          "\n")]
      (begin
        (stdlib.text_buf.text-buf-test-assert-text-buf
          (stdlib.text_buf.append-buffer left right)
          "left-right\n"
          "append buffer")))
    (let
      [original : TextBuf
        (stdlib.text_buf.append (stdlib.text_buf.empty) "keep")]
      (stdlib.text_buf.text-buf-test-assert-text-buf
        (stdlib.text_buf.clear (clone-text-buf (& original)))
        ""
        "clear returns empty")
      (stdlib.text_buf.text-buf-test-assert-text-buf
        (stdlib.text_buf.reset (clone-text-buf (& original)))
        ""
        "reset returns empty")
      (stdlib.text_buf.text-buf-test-assert-text-buf
        original
        "keep"
        "clear leaves original value"))
    (let
      [buf : TextBuf (stdlib.text_buf.append (stdlib.text_buf.empty) "drop")]
      (stdlib.text_buf.clear! buf)
      (stdlib.text_buf.text-buf-test-assert-text-buf
        (clone-text-buf (& buf))
        ""
        "mutable clear empties buffer")
      (stdlib.text_buf.append! buf "again")
      (stdlib.text_buf.text-buf-test-assert-text-buf
        (clone-text-buf (& buf))
        "again"
        "mutable append after clear")
      (stdlib.text_buf.reset! buf)
      (stdlib.text_buf.text-buf-test-assert-text-buf
        buf
        ""
        "mutable reset empties buffer"))))