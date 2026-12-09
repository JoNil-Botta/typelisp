;# FFI boundary helpers.
;#
;# Provides C string marshalling helpers for raw-pointer FFI boundaries. The
;# `c-bytes-copy!` family writes borrowed bytes into caller-owned storage
;# without allocating. `c-bytes-alloc` and `cbytes` allocate a
;# NUL-terminated byte buffer in the active arena and return its `(Ptr u8)`;
;# `c-bytes-alloc` returns null for an interior NUL byte, while the short
;# `cbytes`/`cstr` aliases trap so a NULL never reaches C unchecked.
;# Compatibility `c-string-*` wrappers borrow their input text as bytes and
;# delegate to the byte-slice path.
;#
;# Usage: `(import stdlib.ffi)`
;#
;# ```typelisp run
;# ;; doctest-exit: 0
;# (import stdlib.ffi)
;# (define (main) : i64
;#   (let
;#     [ptr : (Ptr u8) (ffi.cstr "abc")]
;#     (if (or
;#       (ptr-null? ptr)
;#       (not (= (cast (unsafe (ptr-read (ptr-offset ptr 3))) : i64) 0)))
;#       1
;#       0)))
;# ```
(import stdlib.byte_buf)
(import stdlib.checked_size)
(cfg test (import stdlib.test))

;: Result type for copying TypeLisp bytes into caller-owned C string storage.
(defenum FfiCStringCopyResult
  (:must-use)
  (FfiCStringCopyOk i64)
  (FfiCStringInteriorNul)
  (FfiCStringBufferTooSmall i64))

;: Return the byte count needed for a NUL-terminated copy of `view`.
(define (c-bytes-required-bytes [view : (& source bytes)]) : i64
  (+ (byte_buf.bytes-length view) 1))

;: Return true when `view` contains an interior NUL byte.
(define (c-bytes-interior-nul? [view : (& source bytes)]) : bool
  (let
    [n : i64 (byte_buf.bytes-length view)]
    [i : i64 0]
    [found : bool false]
    (while (and (not found) (< i n))
      (if (= (byte_buf.bytes-ref view i) (cast '\0' : u8))
        (set! found true)
        (set! i (+ i 1))))
    found))

;: Copy exactly `n` bytes from `view` into `dst`.
;:
;: Traps before writing when `n` is negative or exceeds `(bytes-length view)`.
;: The caller must ensure `dst` points to writable storage for at least `n`
;: bytes.
(unsafe
  (define (c-bytes-copy-bytes!
    [view : (& source bytes)]
    [dst : (MutPtr u8)]
    [n : i64]) : unit
    (byte_buf.check-range (byte_buf.bytes-length view) 0 n)
    (let
      [i : i64 0]
      (while (< i n)
        (unsafe
          (ptr-write! (ptr-offset dst i) (byte_buf.bytes-ref view i)))
        (set! i (+ i 1))))))

;: Copy `view` to caller-owned mutable storage and append the trailing NUL byte.
;:
;: Returns `FfiCStringInteriorNul` without writing when `view` contains a NUL
;: byte. Returns `FfiCStringBufferTooSmall required` without writing when
;: `capacity` is smaller than `(c-bytes-required-bytes view)`; a null `dst`
;: counts as zero capacity. On success, returns `FfiCStringCopyOk
;: bytes-written`, where `bytes-written` includes the trailing NUL. Raw-pointer
;: validity, alignment, and lifetime remain the caller's responsibility.
(unsafe
  (define (c-bytes-copy!
    [view : (& source bytes)]
    [dst : (MutPtr u8)]
    [capacity : i64]) : FfiCStringCopyResult
    (let
      [needed : i64 (c-bytes-required-bytes view)]
      (if (c-bytes-interior-nul? view)
        (FfiCStringInteriorNul)
        (if (or (ptr-null? dst) (< capacity needed))
          (FfiCStringBufferTooSmall needed)
          (let
            [n : i64 (byte_buf.bytes-length view)]
            (unsafe
              (c-bytes-copy-bytes! view dst n))
            (unsafe
              (ptr-write! (ptr-offset dst n) (cast '\0' : u8)))
            (FfiCStringCopyOk needed)))))))

;: Allocate a NUL-terminated C string copy of `view` in the active arena.
;:
;: Returns null when `view` contains an interior NUL byte. On success, the
;: returned pointer remains valid until the active arena is rewound, reset, or
;: destroyed; callers must not free it and must not use it after the owning arena
;: is invalidated.
(define (c-bytes-alloc [view : (& source bytes)]) : (Ptr u8)
  (if (c-bytes-interior-nul? view)
    (ptr-null : (Ptr u8))
    (let
      [needed : i64 (c-bytes-required-bytes view)]
      [n : i64 (byte_buf.bytes-length view)]
      [buf : (__tl_dyn-array u8) (__tl_make-array u8 needed)]
      [dst : (MutPtr u8)
        (unsafe
          (__tl_array-data buf))]
      (unsafe
        (c-bytes-copy-bytes! view dst n))
      (unsafe
        (ptr-write! (ptr-offset dst n) (cast '\0' : u8)))
      (unsafe
        (ptr-cast dst : (Ptr u8))))))

;: Allocate a NUL-terminated C string copy of `view`, trapping on interior NUL.
;:
;: Like `c-bytes-alloc`, but never returns null: an interior NUL byte aborts
;: with `ffi: interior NUL byte in C string`. Use `c-bytes-alloc` to handle
;: that case without trapping.
(define (cbytes [view : (& source bytes)]) : (Ptr u8)
  (let
    [ptr : (Ptr u8) (c-bytes-alloc view)]
    (if (ptr-null? ptr)
      (checked_size.size-abort "ffi: interior NUL byte in C string\n")
      ptr)))

;: Return the byte count needed for a NUL-terminated copy of `text`.
(define (c-string-required-bytes [text : (& text str)]) : i64
  (c-bytes-required-bytes (byte_buf.str-as-bytes text)))

;: Return true when `text` contains an interior NUL byte.
(define (c-string-interior-nul? [text : (& text str)]) : bool
  (c-bytes-interior-nul? (byte_buf.str-as-bytes text)))

;: Copy exactly `n` bytes from `text` into `dst`.
;:
;: Traps before writing when `n` is negative or exceeds `(string-length text)`.
;: The caller must ensure `dst` points to writable storage for at least `n`
;: bytes.
(unsafe
  (define (c-string-copy-bytes!
    [text : (& text str)]
    [dst : (MutPtr u8)]
    [n : i64]) : unit
    (unsafe
      (c-bytes-copy-bytes! (byte_buf.str-as-bytes text) dst n))))

;: Copy `text` to caller-owned mutable storage and append the trailing NUL byte.
;:
;: Compatibility wrapper over `c-bytes-copy!`.
(unsafe
  (define (c-string-copy!
    [text : (& text str)]
    [dst : (MutPtr u8)]
    [capacity : i64]) : FfiCStringCopyResult
    (unsafe
      (c-bytes-copy! (byte_buf.str-as-bytes text) dst capacity))))

;: Allocate a NUL-terminated C string copy in the active arena.
;:
;: Compatibility wrapper over `c-bytes-alloc`.
(define (c-string-alloc [text : (& text str)]) : (Ptr u8)
  (c-bytes-alloc (byte_buf.str-as-bytes text)))

;: Allocate a NUL-terminated C string copy of `text`, trapping on interior NUL.
;:
;: Compatibility wrapper over `cbytes`.
(define (cstr [text : (& text str)]) : (Ptr u8)
  (cbytes (byte_buf.str-as-bytes text)))

;: Inline test helper that reads a mutable byte pointer at `index`.
(unsafe
  (define (test-read-u8 [ptr : (MutPtr u8)] [index : i64]) : u8
    (unsafe
      (ptr-read (ptr-offset ptr index)))))

;: Inline test helper that reads a const byte pointer at `index`.
(unsafe
  (define (test-read-const-u8 [ptr : (Ptr u8)] [index : i64]) : u8
    (unsafe
      (ptr-read (ptr-offset ptr index)))))

;: Inline test helper that writes `value` to a mutable byte pointer.
;:
;: Traps when `value` is outside 0..255 instead of truncating it.
(unsafe
  (define (test-write-u8! [ptr : (MutPtr u8)] [index : i64] [value : i64]) : unit
    (if (or (< value 0) (> value 255))
      (checked_size.size-abort "ffi: byte value out of range\n")
      unit)
    (unsafe
      (ptr-write! (ptr-offset ptr index) (cast value : u8)))))

;: Inline test helper that forces a test failure.
(define (test-fail) : unit
  (/ 1 0)
  unit)

;: Inline test assertion for byte values.
(define (test-assert-u8-eq [actual : u8] [expected : i64]) : unit
  (if (= (cast actual : i64) expected)
    unit
    (test-fail)))

;: Inline test assertion for successful C string copies.
(define (test-assert-copy-ok [result : FfiCStringCopyResult] [expected : i64]) : unit
  (match result
    [(FfiCStringCopyOk written)
      (if (= written expected)
        unit
        (test-fail))]
    [_ (test-fail)]))

;: Inline test assertion for too-small C string copy buffers.
(define (test-assert-too-small [result : FfiCStringCopyResult] [expected : i64]) : unit
  (match result
    [(FfiCStringBufferTooSmall required)
      (if (= required expected)
        unit
        (test-fail))]
    [_ (test-fail)]))

;: Inline test assertion for rejected interior NUL strings.
(define (test-assert-interior-nul [result : FfiCStringCopyResult]) : unit
  (match result
    [(FfiCStringInteriorNul) unit]
    [_ (test-fail)]))

;: Inline test helper that builds a string containing an interior NUL byte.
(define (test-string-with-nul) : String
  (let
    [data : (__tl_dyn-array u8) (__tl_make-array u8 3)]
    [dst : (MutPtr u8)
      (unsafe
        (__tl_array-data data))]
    (unsafe
      (test-write-u8! dst 0 97)
      (test-write-u8! dst 1 0)
      (test-write-u8! dst 2 98))
    (unsafe
      (string-from-bytes (ptr-cast dst : (Ptr u8)) 3))))

(test
  ffi-c-string-api
  (test.assert-true
    (= (c-string-required-bytes "") 1)
    "ffi-c-string-api: (= (c-string-required-bytes \"\") 1)")
  (test.assert-true
    (= (c-string-required-bytes "abc") 4)
    "ffi-c-string-api: (= (c-string-required-bytes \"abc\") 4)")
  (let
    [view-text : String "bytes"]
    [view : (& view-text bytes) (byte_buf.str-as-bytes (& view-text))]
    (test.assert-true
      (= (c-bytes-required-bytes view) 6)
      "ffi-c-string-api: (= (c-bytes-required-bytes view) 6)")
    (test.assert-true
      (not (c-bytes-interior-nul? view))
      "ffi-c-string-api: (not (c-bytes-interior-nul? view))"))
  (test.assert-true
    (not (c-string-interior-nul? "abc"))
    "ffi-c-string-api: (not (c-string-interior-nul? \"abc\"))")
  (let
    [empty-storage : (__tl_dyn-array u8) (__tl_make-array u8 1)]
    [empty-buf : (MutPtr u8)
      (unsafe
        (__tl_array-data empty-storage))]
    (unsafe
      (test-assert-copy-ok (c-string-copy! "" empty-buf 1) 1)
      (test-assert-u8-eq (test-read-u8 empty-buf 0) 0)))
  (let
    [exact-storage : (__tl_dyn-array u8) (__tl_make-array u8 4)]
    [exact : (MutPtr u8)
      (unsafe
        (__tl_array-data exact-storage))]
    (unsafe
      (test-assert-copy-ok (c-string-copy! "abc" exact 4) 4)
      (test-assert-u8-eq (test-read-u8 exact 0) 97)
      (test-assert-u8-eq (test-read-u8 exact 1) 98)
      (test-assert-u8-eq (test-read-u8 exact 2) 99)
      (test-assert-u8-eq (test-read-u8 exact 3) 0)))
  (let
    [bytes-text : String "buf"]
    [bytes-view : (& bytes-text bytes) (byte_buf.str-as-bytes (& bytes-text))]
    [bytes-storage : (__tl_dyn-array u8) (__tl_make-array u8 4)]
    [bytes-dst : (MutPtr u8)
      (unsafe
        (__tl_array-data bytes-storage))]
    (unsafe
      (test-assert-copy-ok (c-bytes-copy! bytes-view bytes-dst 4) 4)
      (test-assert-u8-eq (test-read-u8 bytes-dst 0) 98)
      (test-assert-u8-eq (test-read-u8 bytes-dst 1) 117)
      (test-assert-u8-eq (test-read-u8 bytes-dst 2) 102)
      (test-assert-u8-eq (test-read-u8 bytes-dst 3) 0)))
  (let
    [small-storage : (__tl_dyn-array u8) (__tl_make-array u8 3)]
    [small : (MutPtr u8)
      (unsafe
        (__tl_array-data small-storage))]
    (unsafe
      (test-write-u8! small 0 77)
      (test-assert-too-small (c-string-copy! "abc" small 3) 4)
      (test-assert-u8-eq (test-read-u8 small 0) 77)))
  (let
    [with-nul : String (test-string-with-nul)]
    [nul-storage : (__tl_dyn-array u8) (__tl_make-array u8 4)]
    [nul-buf : (MutPtr u8)
      (unsafe
        (__tl_array-data nul-storage))]
    (unsafe
      (test-write-u8! nul-buf 0 88))
    (test.assert-true
      (c-string-interior-nul? with-nul)
      "ffi-c-string-api: (c-string-interior-nul? with-nul)")
    (unsafe
      (test-assert-interior-nul (c-string-copy! with-nul nul-buf 4))
      (test-assert-u8-eq (test-read-u8 nul-buf 0) 88)))
  (let
    [binary : byte_buf.ByteBuf
      (byte_buf.push
        (byte_buf.push (byte_buf.new) (cast 97 : u8))
        (cast 0 : u8))]
    [binary-view : (& binary bytes) (byte_buf.as-bytes (& binary))]
    [binary-storage : (__tl_dyn-array u8) (__tl_make-array u8 3)]
    [binary-buf : (MutPtr u8)
      (unsafe
        (__tl_array-data binary-storage))]
    (unsafe
      (test-write-u8! binary-buf 0 66))
    (test.assert-true
      (c-bytes-interior-nul? binary-view)
      "ffi-c-string-api: (c-bytes-interior-nul? binary-view)")
    (unsafe
      (test-assert-interior-nul (c-bytes-copy! binary-view binary-buf 3))
      (test-assert-u8-eq (test-read-u8 binary-buf 0) 66)))
  (let
    [empty-ptr : (Ptr u8) (c-string-alloc "")]
    (test.assert-true
      (not (ptr-null? empty-ptr))
      "ffi-c-string-api: (not (ptr-null? empty-ptr))")
    (unsafe
      (test-assert-u8-eq (test-read-const-u8 empty-ptr 0) 0)))
  (let
    [ptr : (Ptr u8) (c-string-alloc "abc")]
    (test.assert-true
      (not (ptr-null? ptr))
      "ffi-c-string-api: (not (ptr-null? ptr))")
    (unsafe
      (test-assert-u8-eq (test-read-const-u8 ptr 0) 97)
      (test-assert-u8-eq (test-read-const-u8 ptr 1) 98)
      (test-assert-u8-eq (test-read-const-u8 ptr 2) 99)
      (test-assert-u8-eq (test-read-const-u8 ptr 3) 0)))
  (let
    [bytes-text : String "pq"]
    [bytes-view : (& bytes-text bytes) (byte_buf.str-as-bytes (& bytes-text))]
    [bytes-ptr : (Ptr u8) (cbytes bytes-view)]
    (test.assert-true
      (not (ptr-null? bytes-ptr))
      "ffi-c-string-api: (not (ptr-null? bytes-ptr))")
    (unsafe
      (test-assert-u8-eq (test-read-const-u8 bytes-ptr 0) 112)
      (test-assert-u8-eq (test-read-const-u8 bytes-ptr 1) 113)
      (test-assert-u8-eq (test-read-const-u8 bytes-ptr 2) 0)))
  (let
    [alias-ptr : (Ptr u8) (cstr "xy")]
    (test.assert-true
      (not (ptr-null? alias-ptr))
      "ffi-c-string-api: (not (ptr-null? alias-ptr))")
    (unsafe
      (test-assert-u8-eq (test-read-const-u8 alias-ptr 0) 120)
      (test-assert-u8-eq (test-read-const-u8 alias-ptr 1) 121)
      (test-assert-u8-eq (test-read-const-u8 alias-ptr 2) 0)))
  (let
    [with-nul : String (test-string-with-nul)]
    (test.assert-true
      (ptr-null? (c-string-alloc with-nul))
      "ffi-c-string-api: (ptr-null? (c-string-alloc with-nul))")))

(test
  ffi-hardening
  (let
    [null-dst : (MutPtr u8) (ptr-null : (MutPtr u8))]
    (unsafe
      (test-assert-too-small (c-string-copy! "abc" null-dst 4) 4)
      (test-assert-too-small (c-string-copy! "" null-dst 1) 1)))
  (let
    [text : String "abc"]
    [view : (& text bytes) (byte_buf.str-as-bytes (& text))]
    [storage : (__tl_dyn-array u8) (__tl_make-array u8 3)]
    [dst : (MutPtr u8)
      (unsafe
        (__tl_array-data storage))]
    (unsafe
      (test-write-u8! dst 0 77)
      (c-bytes-copy-bytes! view dst 0)
      (test-assert-u8-eq (test-read-u8 dst 0) 77)
      (c-bytes-copy-bytes! view dst 3)
      (test-assert-u8-eq (test-read-u8 dst 0) 97)
      (test-assert-u8-eq (test-read-u8 dst 2) 99)
      (test-write-u8! dst 1 0)
      (test-write-u8! dst 2 255)
      (test-assert-u8-eq (test-read-u8 dst 1) 0)
      (test-assert-u8-eq (test-read-u8 dst 2) 255)))
  (let
    [bytes-text : String "ok"]
    [bytes-ptr : (Ptr u8) (cbytes (byte_buf.str-as-bytes (& bytes-text)))]
    [text-ptr : (Ptr u8) (cstr "")]
    (unsafe
      (test-assert-u8-eq (test-read-const-u8 bytes-ptr 2) 0)
      (test-assert-u8-eq (test-read-const-u8 text-ptr 0) 0)))
  (let
    [with-nul : String (test-string-with-nul)]
    (test.assert-true
      (ptr-null? (c-bytes-alloc (byte_buf.str-as-bytes (& with-nul))))
      "ffi-hardening: c-bytes-alloc keeps returning null for interior NUL")))