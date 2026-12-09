;# String utility library for TypeLisp.
;#
;# Provides string operations built on compiler/runtime primitives. Public
;# helpers route through the compiler intrinsics `__tl_string_length`,
;# `__tl_string_ref`, `__tl_string_eq`, and `__tl_string_to_int`.
;#
;# Usage: `(import stdlib.string)`
;#
;# ```typelisp
;# (import stdlib.string)
;# (define ok : bool
;#   (let
;#     [s : String "  alpha  "]
;#     [haystack : String (string.trim-left (& s))]
;#     [needle : String "ph"]
;#     (string.contains (& haystack) (& needle))))
;# ```
(import stdlib.checked_size)

;: Runtime bounds-check trap shared with array/string indexing.
(extern (tl_oob_abort) : never)

;: Runtime helper that builds a borrowed string view record without copying
;: bytes. The public wrappers below perform bounds checks before calling it.
(unsafe
  (extern (tl_str_view [text : (& text str)] [start : i64] [len : i64]) : (&
    text
    str)))

;: Runtime active-arena allocator used by integer rendering.
(extern (string-runtime-alloc [arg0 : i64]) : (MutPtr u8) (:symbol "tl_alloc"))

;; Caller contract: `n >= 0`; `src` points at at least `n` initialized readable
;; bytes; `dst` points at at least `n` writable bytes; and both ranges remain
;; live for the call. The ordinary runtime handles overlapping ranges. The
;; compiler-build forward-only entry additionally requires disjoint ranges.
;; Stage2+ compiler builds use the backend's forward-only entry. All callers of
;; `str-copy-bytes-into` below write a fresh allocation or growth buffer.
(cfg
  (all compiler-build-identity embedded-stdlib-tlci)
  (unsafe
    (extern (string-runtime-copy-bytes!
      [dst : (MutPtr u8)]
      [src : (Ptr u8)]
      [n : i64]) : unit (:symbol "tl_memcpy_fresh"))))

(cfg
  (not (all compiler-build-identity embedded-stdlib-tlci))
  (unsafe
    (extern (string-runtime-copy-bytes!
      [dst : (MutPtr u8)]
      [src : (Ptr u8)]
      [n : i64]) : unit (:symbol "tl_memcpy"))))

;; Internal raw byte-search primitive backed by the selected runtime
;; helper. Returns the zero-based offset in `ptr[0..len)` or -1 when absent.
(unsafe
  (extern (string-runtime-index-of-byte
    [ptr : (Ptr u8)]
    [len : i64]
    [byte : u8]) : i64 (:symbol "tl_memchr")))

;: Return the byte length of borrowed or owned text without allocating.
(define (string-length [text : (& text str)]) : i64
  (__tl_string_length text))

;: Read one byte from borrowed or owned text as a `char` with bounds checking.
(define (string-ref [text : (& text str)] [index : i64]) : char
  (__tl_string_ref text index))

;: Alias for `string-ref`.
(define (char-at [text : (& text str)] [index : i64]) : char
  (__tl_string_ref text index))

;: Write one ASCII byte into an active-arena buffer.
(unsafe
  (define (int->string-write-byte!
    [dst : (MutPtr u8)]
    [offset : i64]
    [byte : i64]) : unit
    (unsafe
      (ptr-write! (ptr-offset dst offset) (cast byte : u8)))))

;: Count decimal digits for a non-positive value without negating i64-min.
;: A comparison ladder instead of a division loop: emitted assembly text
;: formats integers constantly, and comparisons resolve the common short
;: values in one or two steps where each division-loop round cost a full
;: constant divide.
(define (int->string-negative-digit-count [value : i64]) : i64
  (cond
    [(> value -10) 1]
    [(> value -100) 2]
    [(> value -1000) 3]
    [(> value -10000) 4]
    [(> value -100000) 5]
    [(> value -1000000) 6]
    [(> value -10000000) 7]
    [(> value -100000000) 8]
    [(> value -1000000000) 9]
    [(> value -10000000000) 10]
    [(> value -100000000000) 11]
    [(> value -1000000000000) 12]
    [(> value -10000000000000) 13]
    [(> value -100000000000000) 14]
    [(> value -1000000000000000) 15]
    [(> value -10000000000000000) 16]
    [(> value -100000000000000000) 17]
    [(> value -1000000000000000000) 18]
    [else 19]))

;: Write decimal digits for a non-positive value at `base` in `dst`.
(unsafe
  (define (int->string-write-negative-digits!
    [dst : (MutPtr u8)]
    [base : i64]
    [value : i64]
    [digits : i64]) : unit
    (let
      [cursor : i64 value]
      [index : i64 (- digits 1)]
      (while (>= index 0)
        (let
          [next : i64 (/ cursor 10)]
          [digit : i64 (- (* next 10) cursor)]
          (begin
            (unsafe
              (int->string-write-byte! dst (+ base index) (+ 48 digit)))
            (set! cursor next)
            (set! index (- index 1))))))))

;: Return the decimal spelling of `value` in fresh active-arena String storage.
(define (int->string [value : i64]) : String
  (let
    [negative : bool (< value 0)]
    [magnitude : i64
      (if negative
        value
        (- 0 value))]
    [digits : i64 (int->string-negative-digit-count magnitude)]
    [len : i64
      (if negative
        (+ digits 1)
        digits)]
    [buf : (MutPtr u8) (string-runtime-alloc len)]
    (if negative
      (unsafe
        (int->string-write-byte! buf 0 45))
      unit)
    (unsafe
      (int->string-write-negative-digits!
        buf
        (if negative
          1
          0)
        magnitude
        digits))
    (unsafe
      (string-from-bytes (ptr-cast buf : (Ptr u8)) len))))

;: Trap when the requested substring range is outside `text`.
(define (substring-bounds-check [text : (& text str)] [start : i64] [len : i64]) : unit
  (let
    [n : i64 (__tl_string_length text)]
    (cond
      [(< start 0) (tl_oob_abort)]
      [(< len 0) (tl_oob_abort)]
      [(> start n) (tl_oob_abort)]
      [else
        (let
          [remaining : i64 (- n start)]
          (if (> len remaining)
            (tl_oob_abort)
            unit))])))

;: Copy `n` initialized bytes from `src` into `dst` at byte offset `doff`.
;:
;: Unsafe callers must uphold the `string-runtime-copy-bytes!` range contract
;: above, including a non-overflowing destination offset. Compiler-build copies
;: additionally require disjoint ranges; the ordinary runtime permits overlap.
(unsafe
  (define (str-copy-bytes-into
    [src : (Ptr u8)]
    [dst : (MutPtr u8)]
    [doff : i64]
    [n : i64]) : unit
    (unsafe
      (string-runtime-copy-bytes! (ptr-offset dst doff) src n))))

;: Expand to a copy of the `len` bytes at the `(Ptr u8)` `sp` to the
;: `(MutPtr u8)` `dp`. The expansion belongs inside `unsafe`: both ranges must
;: hold `len >= 0` bytes and must not overlap. Whole words go first, then the
;: last word (or, below eight bytes, a pair of four-, two- or one-byte moves)
;: is copied overlapping what is already written, which writes those bytes
;: again with the same values.
(defmacro (string-bytes-copy! [dp : Expr] [sp : Expr] [len : Expr]) : unit
  `(cond
    [(>= ,len 8)
      (let
        [dw : (MutPtr i64) (ptr-cast ,dp : (MutPtr i64))]
        [sw : (Ptr i64) (ptr-cast ,sp : (Ptr i64))]
        [words : i64 (shr ,len 3)]
        [i : i64 0]
        (while (< i words)
          (ptr-write! (ptr-offset dw i) (ptr-read (ptr-offset sw i)))
          (set! i (+ i 1)))
        (ptr-write!
          (ptr-cast (ptr-offset ,dp (- ,len 8)) : (MutPtr i64))
          (ptr-read (ptr-cast (ptr-offset ,sp (- ,len 8)) : (Ptr i64)))))]
    [(>= ,len 4)
      (let
        [head : u32 (ptr-read (ptr-cast ,sp : (Ptr u32)))]
        [tail : u32
          (ptr-read (ptr-cast (ptr-offset ,sp (- ,len 4)) : (Ptr u32)))]
        (ptr-write! (ptr-cast ,dp : (MutPtr u32)) head)
        (ptr-write! (ptr-cast (ptr-offset ,dp (- ,len 4)) : (MutPtr u32)) tail))]
    [(>= ,len 2)
      (let
        [head : u16 (ptr-read (ptr-cast ,sp : (Ptr u16)))]
        [tail : u16
          (ptr-read (ptr-cast (ptr-offset ,sp (- ,len 2)) : (Ptr u16)))]
        (ptr-write! (ptr-cast ,dp : (MutPtr u16)) head)
        (ptr-write! (ptr-cast (ptr-offset ,dp (- ,len 2)) : (MutPtr u16)) tail))]
    [(= ,len 1) (ptr-write! ,dp (ptr-read ,sp))]
    [else unit]))

;: Copy `n` bytes from owned `chunk` into `dst` at byte offset `start`.
;: Unsafe: `0 <= n <= string-length(chunk)` and the destination range must be
;: live, writable and disjoint from the source, without offset overflow.
(unsafe
  (define (str-copy-owned-bytes-into
    [chunk : String]
    [dst : (MutPtr u8)]
    [start : i64]
    [n : i64]) : unit
    (unsafe
      (let
        [src : (Ptr u8) (string-data (& chunk))]
        [dp : (MutPtr u8) (ptr-offset dst start)]
        (string-bytes-copy! dp src n)))))

;: Copy `n` bytes from borrowed `chunk` into `dst` at byte offset `start`.
;: Unsafe: `0 <= n <= string-length(chunk)` and the destination range must be
;: live, writable and disjoint from the source, without offset overflow.
(unsafe
  (define (str-copy-borrowed-bytes-into
    [chunk : (& chunk str)]
    [dst : (MutPtr u8)]
    [start : i64]
    [n : i64]) : unit
    (unsafe
      (let
        [src : (Ptr u8) (string-data chunk)]
        [dp : (MutPtr u8) (ptr-offset dst start)]
        (string-bytes-copy! dp src n)))))

;: Copy a checked borrowed byte range into a fresh active-arena String.
;: Unsafe: the caller must first validate `start` and `len` against `text`.
(unsafe
  (define (substring-copy-checked
    [text : (& text str)]
    [start : i64]
    [len : i64]) : String
    (let
      [src : (Ptr u8)
        (unsafe
          (string-data text))]
      [dst : (MutPtr u8) (string-runtime-alloc len)]
      (unsafe
        (str-copy-bytes-into (ptr-offset src start) dst 0 len))
      (unsafe
        (string-from-bytes (ptr-cast dst : (Ptr u8)) len)))))

;: Return a fresh active-arena String by concatenating two borrowed strings.
(define (append [left : (& left str)] [right : (& right str)]) : String
  (let
    [left-len : i64 (__tl_string_length left)]
    [right-len : i64 (__tl_string_length right)]
    ;; Unchecked by design: a sum of two non-negative lengths that overflows
    ;; wraps negative, and tl_alloc rejects negative sizes before any write.
    [total-len : i64 (+ left-len right-len)]
    [left-src : (Ptr u8)
      (unsafe
        (string-data left))]
    [right-src : (Ptr u8)
      (unsafe
        (string-data right))]
    [dst : (MutPtr u8) (string-runtime-alloc total-len)]
    (unsafe
      (str-copy-bytes-into left-src dst 0 left-len))
    (unsafe
      (str-copy-bytes-into right-src dst left-len right-len))
    (unsafe
      (string-from-bytes (ptr-cast dst : (Ptr u8)) total-len))))

;: Return a fresh active-arena copy of borrowed text.
(define (copy [text : (& text str)]) : String
  (substring text 0 (__tl_string_length text)))

;: Alias for `append`.
(define (concat [left : (& left str)] [right : (& right str)]) : String
  (append left right))

;: Return a fresh active-arena String by concatenating a borrowed Slice in order.
(define (concat-all [parts : (& parts (Slice String))]) : String
  (let
    [count : i64 (array-length parts)]
    [len-index : i64 0]
    [total-len : i64 0]
    [wrapped : i64 0]
    (while (< len-index count)
      (let
        [part : (& parts str) (& (array-ref parts len-index))]
        (set! total-len (+ total-len (__tl_string_length part)))
        (set! wrapped (bit-or wrapped total-len))
        (set! len-index (+ len-index 1))))
    ;; Each prefix adds a non-negative length to a non-negative prefix, so the
    ;; first overflow leaves a negative prefix in `wrapped`.
    (if (< wrapped 0)
      (checked_size.overflow)
      unit)
    (let
      [dst : (MutPtr u8) (string-runtime-alloc total-len)]
      [copy-index : i64 0]
      [off : i64 0]
      (while (< copy-index count)
        (let
          [part : (& parts str) (& (array-ref parts copy-index))]
          [len : i64 (__tl_string_length part)]
          (unsafe
            (str-copy-bytes-into (string-data part) dst off len))
          (set! off (+ off len))
          (set! copy-index (+ copy-index 1))))
      (unsafe
        (string-from-bytes (ptr-cast dst : (Ptr u8)) total-len)))))

;: Return a fresh active-arena String by concatenating three borrowed strings.
(define (concat3-borrowed [a : (& a str)] [b : (& b str)] [c : (& c str)]) : String
  (let
    [a-len : i64 (__tl_string_length a)]
    [b-len : i64 (__tl_string_length b)]
    [c-len : i64 (__tl_string_length c)]
    [bc-len : i64 (+ b-len c-len)]
    [total-len : i64 (+ a-len bc-len)]
    ;; Non-negative prefix sums: the first overflow leaves a negative prefix,
    ;; and only all-empty parts leave every prefix zero.
    [wrapped : i64 (bit-or bc-len total-len)]
    (if (<= wrapped 0)
      (if (< wrapped 0)
        (checked_size.overflow)
        "")
      (let
        [dst : (MutPtr u8) (string-runtime-alloc total-len)]
        (unsafe
          (str-copy-borrowed-bytes-into a dst 0 a-len))
        (unsafe
          (str-copy-borrowed-bytes-into b dst a-len b-len))
        (unsafe
          (str-copy-borrowed-bytes-into c dst (+ a-len b-len) c-len))
        (unsafe
          (string-from-bytes (ptr-cast dst : (Ptr u8)) total-len))))))

;: Return a fresh active-arena String by concatenating four borrowed strings.
(define (concat4-borrowed
  [a : (& a str)]
  [b : (& b str)]
  [c : (& c str)]
  [d : (& d str)]) : String
  (let
    [a-len : i64 (__tl_string_length a)]
    [b-len : i64 (__tl_string_length b)]
    [c-len : i64 (__tl_string_length c)]
    [d-len : i64 (__tl_string_length d)]
    [cd-len : i64 (+ c-len d-len)]
    [bcd-len : i64 (+ b-len cd-len)]
    [total-len : i64 (+ a-len bcd-len)]
    ;; Non-negative prefix sums: the first overflow leaves a negative prefix,
    ;; and only all-empty parts leave every prefix zero.
    [wrapped : i64 (bit-or cd-len bcd-len total-len)]
    (if (<= wrapped 0)
      (if (< wrapped 0)
        (checked_size.overflow)
        "")
      (let
        [dst : (MutPtr u8) (string-runtime-alloc total-len)]
        (unsafe
          (str-copy-borrowed-bytes-into a dst 0 a-len))
        (unsafe
          (str-copy-borrowed-bytes-into b dst a-len b-len))
        (unsafe
          (str-copy-borrowed-bytes-into c dst (+ a-len b-len) c-len))
        (unsafe
          (str-copy-borrowed-bytes-into d dst (+ a-len (+ b-len c-len)) d-len))
        (unsafe
          (string-from-bytes (ptr-cast dst : (Ptr u8)) total-len))))))

;: Return a fresh active-arena String by concatenating five borrowed strings.
(define (concat5-borrowed
  [a : (& a str)]
  [b : (& b str)]
  [c : (& c str)]
  [d : (& d str)]
  [e : (& e str)]) : String
  (let
    [a-len : i64 (__tl_string_length a)]
    [b-len : i64 (__tl_string_length b)]
    [c-len : i64 (__tl_string_length c)]
    [d-len : i64 (__tl_string_length d)]
    [e-len : i64 (__tl_string_length e)]
    [de-len : i64 (+ d-len e-len)]
    [cde-len : i64 (+ c-len de-len)]
    [bcde-len : i64 (+ b-len cde-len)]
    [total-len : i64 (+ a-len bcde-len)]
    ;; Non-negative prefix sums: the first overflow leaves a negative prefix,
    ;; and only all-empty parts leave every prefix zero.
    [wrapped : i64 (bit-or de-len cde-len bcde-len total-len)]
    (if (<= wrapped 0)
      (if (< wrapped 0)
        (checked_size.overflow)
        "")
      (let
        [dst : (MutPtr u8) (string-runtime-alloc total-len)]
        (unsafe
          (str-copy-borrowed-bytes-into a dst 0 a-len))
        (unsafe
          (str-copy-borrowed-bytes-into b dst a-len b-len))
        (unsafe
          (str-copy-borrowed-bytes-into c dst (+ a-len b-len) c-len))
        (unsafe
          (str-copy-borrowed-bytes-into d dst (+ a-len (+ b-len c-len)) d-len))
        (unsafe
          (str-copy-borrowed-bytes-into
            e
            dst
            (+ a-len (+ b-len (+ c-len d-len)))
            e-len))
        (unsafe
          (string-from-bytes (ptr-cast dst : (Ptr u8)) total-len))))))

;: Return a fresh active-arena String by concatenating three owned strings.
(define (concat3 [a : String] [b : String] [c : String]) : String
  (let
    [a-len : i64 (__tl_string_length a)]
    [b-len : i64 (__tl_string_length b)]
    [c-len : i64 (__tl_string_length c)]
    [bc-len : i64 (+ b-len c-len)]
    [total-len : i64 (+ a-len bc-len)]
    ;; Non-negative prefix sums: the first overflow leaves a negative prefix,
    ;; and only all-empty parts leave every prefix zero.
    [wrapped : i64 (bit-or bc-len total-len)]
    (if (<= wrapped 0)
      (if (< wrapped 0)
        (checked_size.overflow)
        "")
      (let
        [dst : (MutPtr u8) (string-runtime-alloc total-len)]
        (unsafe
          (str-copy-owned-bytes-into a dst 0 a-len))
        (unsafe
          (str-copy-owned-bytes-into b dst a-len b-len))
        (unsafe
          (str-copy-owned-bytes-into c dst (+ a-len b-len) c-len))
        (unsafe
          (string-from-bytes (ptr-cast dst : (Ptr u8)) total-len))))))

;: Return a fresh active-arena String by concatenating four owned strings.
(define (concat4 [a : String] [b : String] [c : String] [d : String]) : String
  (let
    [a-len : i64 (__tl_string_length a)]
    [b-len : i64 (__tl_string_length b)]
    [c-len : i64 (__tl_string_length c)]
    [d-len : i64 (__tl_string_length d)]
    [cd-len : i64 (+ c-len d-len)]
    [bcd-len : i64 (+ b-len cd-len)]
    [total-len : i64 (+ a-len bcd-len)]
    ;; Non-negative prefix sums: the first overflow leaves a negative prefix,
    ;; and only all-empty parts leave every prefix zero.
    [wrapped : i64 (bit-or cd-len bcd-len total-len)]
    (if (<= wrapped 0)
      (if (< wrapped 0)
        (checked_size.overflow)
        "")
      (let
        [dst : (MutPtr u8) (string-runtime-alloc total-len)]
        (unsafe
          (str-copy-owned-bytes-into a dst 0 a-len))
        (unsafe
          (str-copy-owned-bytes-into b dst a-len b-len))
        (unsafe
          (str-copy-owned-bytes-into c dst (+ a-len b-len) c-len))
        (unsafe
          (str-copy-owned-bytes-into d dst (+ a-len (+ b-len c-len)) d-len))
        (unsafe
          (string-from-bytes (ptr-cast dst : (Ptr u8)) total-len))))))

;: Return a fresh active-arena String by concatenating five owned strings.
(define (concat5
  [a : String]
  [b : String]
  [c : String]
  [d : String]
  [e : String]) : String
  (let
    [a-len : i64 (__tl_string_length a)]
    [b-len : i64 (__tl_string_length b)]
    [c-len : i64 (__tl_string_length c)]
    [d-len : i64 (__tl_string_length d)]
    [e-len : i64 (__tl_string_length e)]
    [de-len : i64 (+ d-len e-len)]
    [cde-len : i64 (+ c-len de-len)]
    [bcde-len : i64 (+ b-len cde-len)]
    [total-len : i64 (+ a-len bcde-len)]
    ;; Non-negative prefix sums: the first overflow leaves a negative prefix,
    ;; and only all-empty parts leave every prefix zero.
    [wrapped : i64 (bit-or de-len cde-len bcde-len total-len)]
    (if (<= wrapped 0)
      (if (< wrapped 0)
        (checked_size.overflow)
        "")
      (let
        [dst : (MutPtr u8) (string-runtime-alloc total-len)]
        (unsafe
          (str-copy-owned-bytes-into a dst 0 a-len))
        (unsafe
          (str-copy-owned-bytes-into b dst a-len b-len))
        (unsafe
          (str-copy-owned-bytes-into c dst (+ a-len b-len) c-len))
        (unsafe
          (str-copy-owned-bytes-into d dst (+ a-len (+ b-len c-len)) d-len))
        (unsafe
          (str-copy-owned-bytes-into
            e
            dst
            (+ a-len (+ b-len (+ c-len d-len)))
            e-len))
        (unsafe
          (string-from-bytes (ptr-cast dst : (Ptr u8)) total-len))))))

;: Return a fresh active-arena owned substring copied from borrowed text.
(define (substring [text : (& text str)] [start : i64] [len : i64]) : String
  (substring-bounds-check text start len)
  (unsafe
    (substring-copy-checked text start len)))

;: Return a checked borrowed substring view without copying bytes.
(define (substring-view [text : (& text str)] [start : i64] [len : i64]) : (&
    text
    str)
  (substring-bounds-check text start len)
  (unsafe
    (tl_str_view text start len)))

;: Borrowed alias for `substring-view`.
(define (slice-view [text : (& text str)] [start : i64] [len : i64]) : (&
    text
    str)
  (substring-view text start len))

;: Alias for `substring`.
(define (slice [text : (& text str)] [start : i64] [len : i64]) : String
  (substring text start len))

;: Compare two chars for equality.
(define (char-eq [a : char] [b : char]) : bool
  (= (cast a : i64) (cast b : i64)))

;: Return true if the character is ASCII whitespace.
(define (is-char-whitespace [c : char]) : bool
  (cond
    [(char-eq c ' ') true]
    [(char-eq c '\t') true]
    [(char-eq c '\n') true]
    [else (char-eq c '\r')]))

;: Return the first byte index at or after start, or -1 when absent.
(define (index-of-byte [text : (& text str)] [start : i64] [byte : u8]) : i64
  (let
    [n : i64 (__tl_string_length text)]
    (if (or (< start 0) (>= start n))
      -1
      (let
        [offset : i64
          (unsafe
            (string-runtime-index-of-byte
              (ptr-offset (string-data text) start)
              (- n start)
              byte))]
        (if (< offset 0)
          -1
          (+ start offset))))))

;; Every read lies inside [0, len). Past the whole words, the last 8 bytes are
;; read as one word that overlaps what was already compared; below 8 bytes, the
;; first and the last 4 (or 2) bytes together cover the range, overlapping in
;; the middle -- two compares where a byte loop spends one per byte.
;: Expand to whether the `len` bytes at the `(Ptr u8)` variables `lp` and `rp`
;: are equal. The expansion belongs inside `unsafe` in a function returning
;: bool: both ranges must hold `len >= 0` readable bytes, and a mismatch in the
;: word loop returns false from that function.
(defmacro (string-bytes-eq [lp : Expr] [rp : Expr] [len : Expr]) : bool
  `(cond
    [(= (ptr->int ,lp) (ptr->int ,rp)) true]
    [(>= ,len 8)
      (let
        [lw : (Ptr i64) (ptr-cast ,lp : (Ptr i64))]
        [rw : (Ptr i64) (ptr-cast ,rp : (Ptr i64))]
        [words : i64 (shr ,len 3)]
        [i : i64 0]
        (while (< i words)
          (if (not
            (= (ptr-read (ptr-offset lw i)) (ptr-read (ptr-offset rw i))))
            (return false)
            (set! i (+ i 1))))
        (=
          (ptr-read (ptr-cast (ptr-offset ,lp (- ,len 8)) : (Ptr i64)))
          (ptr-read (ptr-cast (ptr-offset ,rp (- ,len 8)) : (Ptr i64)))))]
    [(>= ,len 4)
      (and
        (=
          (ptr-read (ptr-cast ,lp : (Ptr u32)))
          (ptr-read (ptr-cast ,rp : (Ptr u32))))
        (=
          (ptr-read (ptr-cast (ptr-offset ,lp (- ,len 4)) : (Ptr u32)))
          (ptr-read (ptr-cast (ptr-offset ,rp (- ,len 4)) : (Ptr u32)))))]
    [(>= ,len 2)
      (and
        (=
          (ptr-read (ptr-cast ,lp : (Ptr u16)))
          (ptr-read (ptr-cast ,rp : (Ptr u16))))
        (=
          (ptr-read (ptr-cast (ptr-offset ,lp (- ,len 2)) : (Ptr u16)))
          (ptr-read (ptr-cast (ptr-offset ,rp (- ,len 2)) : (Ptr u16)))))]
    [(= ,len 1) (= (ptr-read ,lp) (ptr-read ,rp))]
    [else true]))

;: Compare two borrowed strings byte-for-byte without allocating.
(define (eq [left : (& left str)] [right : (& right str)]) : bool
  (let
    [left-len : i64 (__tl_string_length left)]
    [right-len : i64 (__tl_string_length right)]
    (if (not (= left-len right-len))
      false
      (unsafe
        (let
          [lp : (Ptr u8) (string-data left)]
          [rp : (Ptr u8) (string-data right)]
          (string-bytes-eq lp rp left-len))))))

;: Alias for `eq`.
;; lint-allow: function-name-case -- compatibility API spelling
(define (string=? [left : (& left str)] [right : (& right str)]) : bool
  (eq left right))

;: Parse a decimal integer from borrowed text using the legacy compatibility rules.
;:
;: `""` and `"-"` parse as 0 and non-digit bytes are not rejected; use
;: `parse-i64` for checked parsing.
;; lint-allow: function-name-case -- compatibility API spelling
(define (>int [text : (& text str)]) : i64
  (__tl_string_to_int text))

;: Why `parse-i64` rejected its input.
(defenum ParseI64Error
  ;; Empty text, or a sign with no digits.
  (ParseI64Empty)
  ;; Zero-based byte offset of the first byte that is not a decimal digit.
  (ParseI64InvalidDigit i64)
  ;; A well-formed number outside the i64 range.
  (ParseI64Overflow))

;: Result of `parse-i64`.
(defenum ResultParseI64
  (OkParseI64 i64)
  (ErrParseI64 ParseI64Error))

;: Parse borrowed text as a checked decimal i64.
;:
;: The text is an optional `+` or `-` followed by one or more decimal digits,
;: and covers exactly `-9223372036854775808` to `9223372036854775807`; `"-0"`
;: is 0. Whitespace and every other byte are invalid digits. An invalid digit
;: is reported before overflow, at the offset of the first such byte. Does not
;: allocate.
;:
;: ```typelisp
;: (import stdlib.string)
;: (define parsed : i64
;:   (match (string.parse-i64 "-42")
;:     [(string.ResultParseI64.OkParseI64 value) value]
;:     [(string.ResultParseI64.ErrParseI64 _) 0]))
;: ```
(define (parse-i64 [text : (& text str)]) : ResultParseI64
  (let
    [len : i64 (__tl_string_length text)]
    [first : char
      (if (> len 0)
        (__tl_string_ref text 0)
        '0')]
    [negative : bool (= first '-')]
    [start : i64
      (if (or negative (= first '+'))
        1
        0)]
    ;; Accumulate as a non-positive value so the i64 minimum fits.
    [limit : i64
      (if negative
        (- -9223372036854775807 1)
        -9223372036854775807)]
    [cutoff : i64 (/ limit 10)]
    [cutlim : i64 (neg (% limit 10))]
    [acc : i64 0]
    [overflow : bool false]
    [invalid : i64 -1]
    [index : i64 start]
    (while (and (< index len) (< invalid 0))
      (let
        [c : char (__tl_string_ref text index)]
        (if (and (>= c '0') (<= c '9'))
          (let
            [digit : i64 (- (cast c : i64) 48)]
            (cond
              [overflow unit]
              [(or (< acc cutoff) (and (= acc cutoff) (> digit cutlim)))
                (set! overflow true)]
              [else (set! acc (- (* acc 10) digit))]))
          (set! invalid index)))
      (set! index (+ index 1)))
    (cond
      [(>= start len) (ErrParseI64 (ParseI64Empty))]
      [(>= invalid 0) (ErrParseI64 (ParseI64InvalidDigit invalid))]
      [overflow (ErrParseI64 (ParseI64Overflow))]
      [negative (OkParseI64 acc)]
      [else (OkParseI64 (neg acc))])))

;: Return a borrowed view of text with leading whitespace removed.
(define (trim-left-view [s : (& s str)]) : (& s str)
  (let
    [n : i64 (__tl_string_length s)]
    [i : i64 0]
    [done : bool false]
    (while (and (not done) (< i n))
      (if (is-char-whitespace (__tl_string_ref s i))
        (set! i (+ i 1))
        (set! done true)))
    (substring-view s i (- n i))))

;: Trim leading whitespace from borrowed text.
(define (trim-left [s : (& s str)]) : String
  (let
    [n : i64 (__tl_string_length s)]
    [i : i64 0]
    [done : bool false]
    (while (and (not done) (< i n))
      (if (is-char-whitespace (__tl_string_ref s i))
        (set! i (+ i 1))
        (set! done true)))
    (substring s i (- n i))))

;: Return a borrowed view of text with trailing whitespace removed.
(define (trim-right-view [s : (& s str)]) : (& s str)
  (let
    [n : i64 (__tl_string_length s)]
    [i : i64 (- n 1)]
    [done : bool false]
    (while (and (not done) (>= i 0))
      (if (is-char-whitespace (__tl_string_ref s i))
        (set! i (- i 1))
        (set! done true)))
    (substring-view s 0 (+ i 1))))

;: Trim trailing whitespace from borrowed text.
(define (trim-right [s : (& s str)]) : String
  (let
    [n : i64 (__tl_string_length s)]
    [i : i64 (- n 1)]
    [done : bool false]
    (while (and (not done) (>= i 0))
      (if (is-char-whitespace (__tl_string_ref s i))
        (set! i (- i 1))
        (set! done true)))
    (substring s 0 (+ i 1))))

;: Return a borrowed view of text with leading and trailing whitespace removed.
(define (trim-view [s : (& s str)]) : (& s str)
  (let
    [n : i64 (__tl_string_length s)]
    [start : i64 0]
    [end : i64 (- n 1)]
    [done-left : bool false]
    [done-right : bool false]
    (while (and (not done-left) (< start n))
      (if (is-char-whitespace (__tl_string_ref s start))
        (set! start (+ start 1))
        (set! done-left true)))
    (while (and (not done-right) (>= end start))
      (if (is-char-whitespace (__tl_string_ref s end))
        (set! end (- end 1))
        (set! done-right true)))
    (substring-view s start (- (+ end 1) start))))

;: Trim whitespace from both ends of borrowed text.
(define (trim [s : (& s str)]) : String
  (let
    [n : i64 (__tl_string_length s)]
    [start : i64 0]
    [end : i64 (- n 1)]
    [done-left : bool false]
    [done-right : bool false]
    (while (and (not done-left) (< start n))
      (if (is-char-whitespace (__tl_string_ref s start))
        (set! start (+ start 1))
        (set! done-left true)))
    (while (and (not done-right) (>= end start))
      (if (is-char-whitespace (__tl_string_ref s end))
        (set! end (- end 1))
        (set! done-right true)))
    (substring s start (- (+ end 1) start))))

;: Return true if haystack contains needle at any position.
(define (contains [haystack : (& haystack str)] [needle : (& needle str)]) : bool
  (let
    [hlen : i64 (__tl_string_length haystack)]
    [nlen : i64 (__tl_string_length needle)]
    (if (= nlen 0)
      true
      (if (> nlen hlen)
        false
        (let
          [found : bool false]
          [i : i64 0]
          (while (and (not found) (<= i (- hlen nlen)))
            (if (is-string-prefix-at haystack needle i)
              (set! found true)
              (set! i (+ i 1))))
          found)))))

;: Return true if borrowed haystack contains the character c.
(define (contains-char [haystack : (& haystack str)] [c : char]) : bool
  (>= (index-of-byte haystack 0 (cast c : u8)) 0))

;: Replace first occurrence of old with new in s.
;:
;: Returns s unchanged if old is not present. Full multi-replace needs a string
;: builder.
(define (replace [s : String] [old : String] [new : String]) : String
  (let
    [hlen : i64 (__tl_string_length s)]
    [olen : i64 (__tl_string_length old)]
    [i : i64 0]
    [found : bool false]
    (while (and (not found) (<= i (- hlen olen)))
      (let
        [j : i64 0]
        [ok : bool true]
        (while (and ok (< j olen))
          (if (char-eq (__tl_string_ref s (+ i j)) (__tl_string_ref old j))
            (set! j (+ j 1))
            (set! ok false)))
        (if ok
          (set! found true)
          (set! i (+ i 1)))))
    (if found
      (concat3
        (substring s 0 i)
        new
        (substring s (+ i olen) (- (- hlen i) olen)))
      s)))

;: Return true if haystack has needle at position start.
(define (is-string-prefix-at
  [haystack : (& haystack str)]
  [needle : (& needle str)]
  [start : i64]) : bool
  (let
    [hlen : i64 (__tl_string_length haystack)]
    [nlen : i64 (__tl_string_length needle)]
    (if (or (< start 0) (> start (- hlen nlen)))
      false
      (unsafe
        (let
          [hp : (Ptr u8) (ptr-offset (string-data haystack) start)]
          [np : (Ptr u8) (string-data needle)]
          (string-bytes-eq hp np nlen))))))

(test
  string-borrowed-str-gate
  (let
    [input : String "borrowed"]
    [view : (& input str) (& input)]
    (test.assert-true
      (= (__tl_string_length view) (__tl_string_length input))
      "string-borrowed-str-gate: (= (__tl_string_length view) (__tl_string_length input))")))

(test
  string-scoped-arena-allocation-policy
  (with-arena
    outer
    (let
      [s : String "  outer  "]
      [outer-trimmed : String (stdlib.string.trim (& s))]
      [outer-slice : String (stdlib.string.substring (& s) 2 5)]
      [outer-suffix : String "-append"]
      [outer-appended : String
        (stdlib.string.append (& outer-trimmed) (& outer-suffix))]
      [outer-number : String (stdlib.string.int->string 12345)]
      [outer-expected : String "outer"]
      [outer-appended-expected : String "outer-append"]
      [outer-number-expected : String "12345"]
      (test.assert-true
        (stdlib.string.eq (& outer-trimmed) (& outer-expected))
        "string-scoped-arena-allocation-policy: (eq (& outer-trimmed) (& outer-expected))")
      (test.assert-true
        (stdlib.string.eq (& outer-slice) (& outer-expected))
        "string-scoped-arena-allocation-policy: (eq (& outer-slice) (& outer-expected))")
      (test.assert-true
        (stdlib.string.eq (& outer-appended) (& outer-appended-expected))
        "string-scoped-arena-allocation-policy: (eq (& outer-appended) (& outer-appended-expected))")
      (test.assert-true
        (stdlib.string.eq (& outer-number) (& outer-number-expected))
        "string-scoped-arena-allocation-policy: (eq (& outer-number) (& outer-number-expected))")
      (with-arena
        inner
        (let
          [inner-replaced : String (stdlib.string.replace "alpha" "ph" "ren")]
          [inner-slice : String (stdlib.string.slice "alphabet" 2 3)]
          [inner-appended : String (stdlib.string.append "inner" "-append")]
          [inner-concat : String (stdlib.string.concat "inner" "-concat")]
          [inner-number : String (stdlib.string.int->string -6789)]
          [inner-borrowed : String
            (stdlib.string.append (& inner-slice) (& inner-replaced))]
          [inner-replaced-expected : String "alrena"]
          [inner-slice-expected : String "pha"]
          [inner-appended-expected : String "inner-append"]
          [inner-concat-expected : String "inner-concat"]
          [inner-number-expected : String "-6789"]
          [inner-borrowed-expected : String "phaalrena"]
          (test.assert-true
            (stdlib.string.eq (& inner-replaced) (& inner-replaced-expected))
            "string-scoped-arena-allocation-policy: (eq (& inner-replaced) (& inner-replaced-expected))")
          (test.assert-true
            (stdlib.string.eq (& inner-slice) (& inner-slice-expected))
            "string-scoped-arena-allocation-policy: (eq (& inner-slice) (& inner-slice-expected))")
          (test.assert-true
            (stdlib.string.eq (& inner-appended) (& inner-appended-expected))
            "string-scoped-arena-allocation-policy: (eq (& inner-appended) (& inner-appended-expected))")
          (test.assert-true
            (stdlib.string.eq (& inner-concat) (& inner-concat-expected))
            "string-scoped-arena-allocation-policy: (eq (& inner-concat) (& inner-concat-expected))")
          (test.assert-true
            (stdlib.string.eq (& inner-number) (& inner-number-expected))
            "string-scoped-arena-allocation-policy: (eq (& inner-number) (& inner-number-expected))")
          (test.assert-true
            (stdlib.string.eq (& inner-borrowed) (& inner-borrowed-expected))
            "string-scoped-arena-allocation-policy: (eq (& inner-borrowed) (& inner-borrowed-expected))")
          (test.assert-true
            (= (__tl_string_length outer-trimmed) 5)
            "string-scoped-arena-allocation-policy: (= (__tl_string_length outer-trimmed) 5)")
          (test.assert-true
            (= (__tl_string_length outer-appended) 12)
            "string-scoped-arena-allocation-policy: (= (__tl_string_length outer-appended) 12)")
          (test.assert-true
            (= (__tl_string_length outer-number) 5)
            "string-scoped-arena-allocation-policy: (= (__tl_string_length outer-number) 5)"))))))

;; Inline test coverage.
(cfg test (import stdlib.test))

(cfg
  test
  (define (string-test-trim-left [s : String]) : String
    (trim-left (& s))))

(cfg
  test
  (define (string-test-trim-right [s : String]) : String
    (trim-right (& s))))

(cfg
  test
  (define (string-test-trim [s : String]) : String
    (trim (& s))))

(cfg
  test
  (define (string-test-contains [haystack : String] [needle : String]) : bool
    (contains (& haystack) (& needle))))

(cfg
  test
  (define (string-test-contains-char [haystack : String] [c : char]) : bool
    (contains-char (& haystack) c)))

(cfg
  test
  (define (string-test-with-nul) : String
    (let
      [bytes : (__tl_dyn-array u8) (__tl_make-array u8 3)]
      [dst : (MutPtr u8)
        (unsafe
          (__tl_array-data bytes))]
      (set! (array-ref bytes 0) (cast 'a' : u8))
      (set! (array-ref bytes 1) (cast 0 : u8))
      (set! (array-ref bytes 2) (cast 'b' : u8))
      (unsafe
        (string-from-bytes (ptr-cast dst : (Ptr u8)) 3)))))

(cfg
  test
  (define (string-test-eq-explicit-borrow [left : String] [right : String]) : bool
    (eq (& left) (& right))))

(cfg
  test
  (define (string-test-to-int-explicit-borrow [text : String]) : i64
    (>int (& text))))

(cfg
  test
  (define (string-test-copy-explicit-borrow [text : String]) : String
    (copy (& text))))

(cfg
  test
  (define (string-test-append-explicit-borrow [left : String] [right : String]) : String
    (append (& left) (& right))))

(cfg
  test
  (define (string-test-concat-explicit-borrow [left : String] [right : String]) : String
    (concat (& left) (& right))))

(cfg
  test
  (define (string-test-append-auto-borrow-param
    [left : String]
    [right : String]) : bool
    (let
      [joined : String (append left right)]
      (and
        (string=? joined "owned-param")
        (and (string=? left "owned") (string=? right "-param"))))))

(cfg
  test
  (define (string-test-concat-all-empty) : String
    (let
      [parts : (Array String 0) (array)]
      (concat-all (& parts)))))

(cfg
  test
  (define (string-test-concat-all-many) : String
    (let
      [parts : (Array String 6) (array "ab" "" "cd" "ef" "" "gh")]
      (concat-all (& parts)))))

(cfg
  test
  (define (string-test-substring [text : String] [start : i64] [len : i64]) : String
    (substring (& text) start len)))

(cfg
  test
  (define (string-test-slice-explicit-borrow
    [text : String]
    [start : i64]
    [len : i64]) : String
    (slice (& text) start len)))

(cfg
  test
  (define (string-test-substring-view-eq
    [text : String]
    [start : i64]
    [len : i64]
    [expected : String]) : bool
    (eq (substring-view (& text) start len) (& expected))))

(cfg
  test
  (define (string-test-substring-view-len
    [text : String]
    [start : i64]
    [len : i64]) : i64
    (__tl_string_length (substring-view (& text) start len))))

(cfg
  test
  (define (string-test-slice-view-eq
    [text : String]
    [start : i64]
    [len : i64]
    [expected : String]) : bool
    (eq (slice-view (& text) start len) (& expected))))

(cfg
  test
  (define (string-test-trim-left-view-eq [s : String] [expected : String]) : bool
    (eq (trim-left-view (& s)) (& expected))))

(cfg
  test
  (define (string-test-trim-right-view-eq [s : String] [expected : String]) : bool
    (eq (trim-right-view (& s)) (& expected))))

(cfg
  test
  (define (string-test-trim-view-eq [s : String] [expected : String]) : bool
    (eq (trim-view (& s)) (& expected))))

(cfg
  test
  (define (string-test-prefix-at
    [haystack : String]
    [needle : String]
    [start : i64]) : bool
    (is-string-prefix-at (& haystack) (& needle) start)))

(cfg
  test
  (test
    string-api-edges
    (test.assert-true (is-char-whitespace ' ') "space is whitespace")
    (test.assert-true (is-char-whitespace '\t') "tab is whitespace")
    (test.assert-true (is-char-whitespace '\n') "newline is whitespace")
    (test.assert-true (is-char-whitespace '\r') "return is whitespace")
    (test.assert-false (is-char-whitespace 'A') "letter is not whitespace")
    (test.assert-true (char-eq 'A' 'A') "same chars compare equal")
    (test.assert-false (char-eq 'A' 'B') "different chars do not compare equal")
    (test.assert-true (eq "" "") "empty strings compare equal")
    (test.assert-true (eq "hello" "hello") "same strings compare equal")
    (test.assert-true
      (string=? "alias" (append "ali" "as"))
      "string=? aliases eq")
    (test.assert-owned-string-eq
      (append "" "")
      ""
      "append handles two empty strings")
    (test.assert-owned-string-eq
      (append "" "right")
      "right"
      "append handles empty left")
    (test.assert-owned-string-eq
      (append "left" "")
      "left"
      "append handles empty right")
    (test.assert-owned-string-eq
      (append "foo" "bar")
      "foobar"
      "append concatenates short strings")
    (test.assert-owned-string-eq
      (append
        "abcdefghijklmnopqrstuvwxyz"
        "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ")
      "abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ"
      "append concatenates long strings")
    (test.assert-owned-string-eq
      (concat "con" "cat")
      "concat"
      "concat aliases append")
    (test.assert-owned-string-eq
      (string-test-concat-all-empty)
      ""
      "concat-all handles an empty parts array")
    (test.assert-owned-string-eq
      (string-test-concat-all-many)
      "abcdefgh"
      "concat-all concatenates many parts")
    (test.assert-owned-string-eq
      (concat3 "a" "b" "c")
      "abc"
      "concat3 concatenates three strings")
    (test.assert-owned-string-eq
      (concat4 "a" "b" "c" "d")
      "abcd"
      "concat4 concatenates four strings")
    (test.assert-owned-string-eq
      (concat5 "a" "b" "c" "d" "e")
      "abcde"
      "concat5 concatenates five strings")
    (test.assert-owned-string-eq
      (string-test-copy-explicit-borrow "borrow-copy")
      "borrow-copy"
      "copy copies explicitly borrowed text")
    (test.assert-owned-string-eq
      (string-test-append-explicit-borrow "bor" "row")
      "borrow"
      "append concatenates explicitly borrowed inputs")
    (test.assert-owned-string-eq
      (string-test-concat-explicit-borrow "" "borrowed")
      "borrowed"
      "concat handles empty explicitly borrowed input")
    (let
      [left : String "owned"]
      [right : String "-place"]
      [joined : String (append left right)]
      (test.assert-owned-string-eq
        joined
        "owned-place"
        "append auto-borrows owned places")
      (test.assert-owned-string-eq
        left
        "owned"
        "append leaves the left owned place usable")
      (test.assert-owned-string-eq
        right
        "-place"
        "append leaves the right owned place usable"))
    (test.assert-true
      (string-test-append-auto-borrow-param "owned" "-param")
      "append auto-borrows owned parameters")
    (test.assert-false (eq "hello" "world") "different strings differ")
    (test.assert-false (eq "hi" "high") "length mismatch differs")
    (test.assert-true
      (string-test-eq-explicit-borrow "borrow" (concat3 "bor" "row" ""))
      "explicitly borrowed string equality compares contents")
    (test.assert-false
      (string-test-eq-explicit-borrow "borrow" "borrows")
      "explicitly borrowed string equality rejects length mismatch")
    (test.assert-i64-eq (>int "") 0 "empty string parses as zero")
    (test.assert-i64-eq (>int "-") 0 "minus-only string parses as zero")
    (test.assert-i64-eq (>int "123") 123 "positive integer parses")
    (test.assert-i64-eq (>int "-42") -42 "negative integer parses")
    (test.assert-i64-eq
      (string-test-to-int-explicit-borrow "12a")
      169
      "explicitly borrowed parser keeps legacy non-digit arithmetic")
    (test.assert-owned-string-eq (int->string 0) "0" "int->string renders zero")
    (test.assert-owned-string-eq
      (int->string 123456789)
      "123456789"
      "int->string renders positive values")
    (test.assert-owned-string-eq
      (int->string -42)
      "-42"
      "int->string renders negative values")
    (test.assert-owned-string-eq
      (int->string 9223372036854775807)
      "9223372036854775807"
      "int->string renders i64 max")
    (test.assert-owned-string-eq
      (int->string (- (- 0 9223372036854775807) 1))
      "-9223372036854775808"
      "int->string renders i64 min")
    (test.assert-owned-string-eq
      (substring "abcdef" 2 3)
      "cde"
      "public substring copies middle slice")
    (test.assert-owned-string-eq
      (slice "abcdef" 6 0)
      ""
      "public slice copies empty boundary slice")
    (test.assert-owned-string-eq
      (string-test-substring "abcdef" 0 6)
      "abcdef"
      "borrowed substring copies full slice")
    (test.assert-owned-string-eq
      (string-test-slice-explicit-borrow "abcdef" 5 1)
      "f"
      "explicitly borrowed slice copies final byte")
    (test.assert-owned-string-eq
      (string-test-substring
        "abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ"
        10
        40)
      "klmnopqrstuvwxyz0123456789ABCDEFGHIJKLMN"
      "borrowed substring copies long slice")
    (begin
      (test.assert-true
        (string-test-substring-view-eq "abcdef" 2 3 "cde")
        "substring-view borrows middle slice")
      (test.assert-i64-eq
        (string-test-substring-view-len "abcdef" 6 0)
        0
        "substring-view borrows empty boundary slice")
      (test.assert-true
        (string-test-slice-view-eq "abcdef" 5 1 "f")
        "string-slice-view aliases borrowed substring view"))
    (test.assert-owned-string-eq
      (string-test-trim-left "  hello")
      "hello"
      "trim-left removes leading spaces")
    (test.assert-owned-string-eq
      (string-test-trim-left "")
      ""
      "trim-left handles empty strings")
    (test.assert-owned-string-eq
      (string-test-trim-right "hello  ")
      "hello"
      "trim-right removes trailing spaces")
    (test.assert-owned-string-eq
      (string-test-trim-right "   ")
      ""
      "trim-right handles all-space strings")
    (test.assert-owned-string-eq
      (string-test-trim "  hello  ")
      "hello"
      "trim removes both sides")
    (test.assert-owned-string-eq
      (string-test-trim "")
      ""
      "trim handles empty strings")
    (begin
      (test.assert-true
        (string-test-trim-left-view-eq "  hello" "hello")
        "trim-left-view removes leading spaces")
      (test.assert-true
        (string-test-trim-right-view-eq "hello  " "hello")
        "trim-right-view removes trailing spaces")
      (test.assert-true
        (string-test-trim-view-eq "  hello  " "hello")
        "trim-view removes both sides")
      (test.assert-true
        (string-test-trim-view-eq "   " "")
        "trim-view handles all-space strings"))
    (test.assert-true
      (string-test-contains "hello" "ell")
      "contains finds middle needle")
    (test.assert-true
      (string-test-contains "hello" "")
      "contains accepts empty needle")
    (test.assert-false
      (string-test-contains "hello" "world")
      "contains reports miss")
    (test.assert-false
      (string-test-contains "hi" "hello")
      "contains rejects too-long needle")
    (test.assert-true
      (string-test-contains-char "hello" 'e')
      "contains-char finds char")
    (test.assert-false
      (string-test-contains-char "hello" 'z')
      "contains-char reports miss")
    (test.assert-false
      (string-test-contains-char "" 'z')
      "contains-char handles empty string")
    (test.assert-i64-eq
      (index-of-byte "hello" 0 (cast 'h' : u8))
      0
      "index-of-byte finds first byte")
    (test.assert-i64-eq
      (index-of-byte "hello" 3 (cast 'l' : u8))
      3
      "index-of-byte honors nonzero start")
    (test.assert-i64-eq
      (index-of-byte "hello" 0 (cast 'z' : u8))
      -1
      "index-of-byte reports miss")
    (test.assert-i64-eq
      (index-of-byte "hello" 5 (cast 'o' : u8))
      -1
      "index-of-byte rejects start at length")
    (test.assert-i64-eq
      (index-of-byte "hello" -1 (cast 'h' : u8))
      -1
      "index-of-byte rejects negative start")
    (test.assert-i64-eq
      (index-of-byte "" 0 (cast 'h' : u8))
      -1
      "index-of-byte handles empty string")
    (let
      [with-nul : String (string-test-with-nul)]
      (test.assert-i64-eq
        (index-of-byte (& with-nul) 0 (cast 0 : u8))
        1
        "index-of-byte finds embedded nul"))
    (test.assert-owned-string-eq
      (replace "hello" "ell" "ipp")
      "hippo"
      "replace middle")
    (test.assert-owned-string-eq
      (replace "hello" "he" "ye")
      "yello"
      "replace prefix")
    (test.assert-owned-string-eq
      (replace "hello" "lo" "p")
      "help"
      "replace suffix")
    (test.assert-owned-string-eq
      (replace "hello" "zz" "yy")
      "hello"
      "replace miss returns input")
    (test.assert-owned-string-eq
      (replace "abc" "" "x")
      "xabc"
      "replace empty needle prefixes")
    (test.assert-true (string-test-prefix-at "hello" "he" 0) "prefix at start")
    (test.assert-true (string-test-prefix-at "hello" "ll" 2) "prefix in middle")
    (test.assert-true
      (string-test-prefix-at "hello" "" 5)
      "empty prefix at end")
    (test.assert-false
      (string-test-prefix-at "hello" "he" -1)
      "negative prefix position")
    (test.assert-false
      (string-test-prefix-at "hello" "hello!" 0)
      "too-long prefix")
    (test.assert-false (string-test-prefix-at "hello" "lo" 4) "prefix past end")
    (test.assert-true (string-test-prefix-at "" "" 0) "empty prefix of empty")
    (test.assert-false
      (string-test-prefix-at "hello" "" 6)
      "empty prefix past end")
    (test.assert-false
      (string-test-prefix-at "hello" "h" 9223372036854775807)
      "largest prefix position")
    (let
      [text : String "0123456789abcdefghijklmnopqrstuvwxyz"]
      ;; Every width class of the word compare, at an unaligned offset.
      (test.assert-true (is-string-prefix-at (& text) "3" 3) "1-byte prefix")
      (test.assert-true (is-string-prefix-at (& text) "34" 3) "2-byte prefix")
      (test.assert-true (is-string-prefix-at (& text) "345" 3) "3-byte prefix")
      (test.assert-true (is-string-prefix-at (& text) "3456" 3) "4-byte prefix")
      (test.assert-true
        (is-string-prefix-at (& text) "3456789" 3)
        "7-byte prefix")
      (test.assert-true
        (is-string-prefix-at (& text) "3456789a" 3)
        "8-byte prefix")
      (test.assert-true
        (is-string-prefix-at (& text) "3456789ab" 3)
        "9-byte prefix")
      (test.assert-true
        (is-string-prefix-at (& text) "3456789abcdefghij" 3)
        "17-byte prefix")
      (test.assert-true
        (is-string-prefix-at (& text) "uvwxyz" 30)
        "prefix ending at the end")
      (test.assert-false (is-string-prefix-at (& text) "X" 3) "1-byte mismatch")
      (test.assert-false
        (is-string-prefix-at (& text) "3X" 3)
        "2-byte mismatch")
      (test.assert-false
        (is-string-prefix-at (& text) "345X" 3)
        "4-byte last-byte mismatch")
      (test.assert-false
        (is-string-prefix-at (& text) "X456789abcdefghij" 3)
        "first-byte mismatch")
      (test.assert-false
        (is-string-prefix-at (& text) "3456789aXcdefghij" 3)
        "second-word mismatch")
      (test.assert-false
        (is-string-prefix-at (& text) "3456789abcdefghiX" 3)
        "last-byte mismatch")
      (test.assert-false
        (is-string-prefix-at (& text) "3456789abcdefghij" 4)
        "shifted prefix")
      (test.assert-true
        (is-string-prefix-at (& text) (& text) 0)
        "whole text at start")
      (test.assert-false
        (is-string-prefix-at (& text) (& text) 1)
        "whole text past start"))))

(cfg
  test
  (define (string-test-parse-i64-ok? [text : String] [want : i64]) : bool
    (match (parse-i64 (& text))
      [(OkParseI64 value) (= value want)]
      [(ErrParseI64 _) false])))

;; The rejection as an i64: the invalid byte offset, -1 for empty, -2 for
;; overflow and -3 for an accepted value.
(cfg
  test
  (define (string-test-parse-i64-error [text : String]) : i64
    (match (parse-i64 (& text))
      [(OkParseI64 _) -3]
      [(ErrParseI64 error)
        (match error
          [(ParseI64Empty) -1]
          [(ParseI64InvalidDigit offset) offset]
          [(ParseI64Overflow) -2])])))

(cfg
  test
  (test
    string-parse-i64
    (test.assert-true (string-test-parse-i64-ok? "0" 0) "zero")
    (test.assert-true
      (string-test-parse-i64-ok? "-0" 0)
      "negative zero is zero")
    (test.assert-true (string-test-parse-i64-ok? "+17" 17) "leading plus")
    (test.assert-true (string-test-parse-i64-ok? "-42" -42) "negative")
    (test.assert-true (string-test-parse-i64-ok? "007" 7) "leading zeros")
    (test.assert-true
      (string-test-parse-i64-ok? "9223372036854775807" 9223372036854775807)
      "i64 maximum")
    (test.assert-true
      (string-test-parse-i64-ok?
        "-9223372036854775808"
        (- -9223372036854775807 1))
      "i64 minimum")
    (test.assert-true
      (string-test-parse-i64-ok?
        "-00009223372036854775808"
        (- -9223372036854775807 1))
      "i64 minimum with leading zeros")
    (test.assert-i64-eq (string-test-parse-i64-error "") -1 "empty text")
    (test.assert-i64-eq (string-test-parse-i64-error "-") -1 "minus only")
    (test.assert-i64-eq (string-test-parse-i64-error "+") -1 "plus only")
    (test.assert-i64-eq
      (string-test-parse-i64-error "9223372036854775808")
      -2
      "one past the maximum overflows")
    (test.assert-i64-eq
      (string-test-parse-i64-error "-9223372036854775809")
      -2
      "one past the minimum overflows")
    (test.assert-i64-eq
      (string-test-parse-i64-error "100000000000000000000")
      -2
      "long number overflows")
    (test.assert-i64-eq (string-test-parse-i64-error "12a") 2 "letter")
    (test.assert-i64-eq (string-test-parse-i64-error " 1") 0 "leading space")
    (test.assert-i64-eq (string-test-parse-i64-error "1 ") 1 "trailing space")
    (test.assert-i64-eq (string-test-parse-i64-error "-+1") 1 "second sign")
    (test.assert-i64-eq (string-test-parse-i64-error "--") 1 "double minus")
    (test.assert-i64-eq
      (string-test-parse-i64-error "99999999999999999999x")
      20
      "invalid digit wins over overflow")
    (test.assert-i64-eq (>int "") 0 ">int keeps the legacy empty result")))