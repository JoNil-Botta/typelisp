(import stdlib.byte_buf as bb)
(import stdlib.format as fmt)
(import stdlib.io)
(import stdlib.profile)
(import stdlib.string)
(import stdlib.text_buf)

(defmacro (matches? [value : Expr] [expected : Expr]) : Expr
  `(string.eq (fmt.format "{0:?}|{0:#?}|{0:x?}|{0:X?}" ,value) ,expected))

(define (goldens?) : bool
  (let
    [empty "[]|[]|[]|[]"]
    [single "[255]|[\n    255,\n]|[ff]|[FF]"]
    [multiple
      "[0, 9, 255]|[\n    0,\n    9,\n    255,\n]|[0, 9, ff]|[0, 9, FF]"]
    [buf (bb.with-capacity 64)]
    (unless
      (and
        (matches? buf empty)
        (matches? (bb.as-bytes buf) empty)
        (matches? (bb.as-mut-bytes (&mut buf)) empty))
      (return false))
    (set! buf (bb.push buf (cast 255 : u8)))
    (unless
      (and
        (matches? buf single)
        (matches? (bb.as-bytes buf) single)
        (matches? (bb.as-mut-bytes (&mut buf)) single))
      (return false))
    (set! buf (bb.clear buf))
    (set! buf (bb.push (bb.push buf (cast 0 : u8)) (cast 9 : u8)))
    (set! buf (bb.push buf (cast 255 : u8)))
    (and
      (matches? buf multiple)
      (matches? (bb.as-bytes buf) multiple)
      (matches? (bb.as-mut-bytes (&mut buf)) multiple)
      (string.eq
        (fmt.format "{:#X?}" buf)
        "[\n    0x0,\n    0x9,\n    0xFF,\n]"))))

(define (append-binary [buf : bb.ByteBuf]) : bb.ByteBuf
  (bb.push
    (bb.append-string (bb.push buf (cast 0 : u8)) "\t\n\r\"\\")
    (cast 127 : u8)))

(define (history?) : bool
  (let
    [slots (__tl_make-array u8 4)]
    [_ (set! (array-ref slots 0) (cast 255 : u8))]
    [_ (set! (array-ref slots 1) (cast 254 : u8))]
    [buf (bb.from-array-prefix slots 1)]
    (unless (string.eq (fmt.format "{:?}" buf) "[255]") (return false))
    (set! buf (bb.reserve buf 64))
    (set! buf (bb.set! buf 0 (cast 1 : u8)))
    (set! buf (append-binary buf))
    (unless
      (string.eq (fmt.format "{:?}" buf) "[1, 0, 9, 10, 13, 34, 92, 127]")
      (return false))
    (let
      [source
        (bb.to-string
          (bb.append-string (append-binary (bb.from-string "a")) "b"))]
      [text-view (bb.str-as-bytes (& source))]
      [from-string (bb.bytes-slice-view text-view 1 7)]
      [whole (bb.as-bytes buf)]
      [middle (bb.bytes-slice-view whole 1 7)]
      [nested (bb.bytes-slice-view middle 4 3)]
      (unless
        (and
          (string.eq (fmt.format "{:?}" from-string) (fmt.format "{:?}" middle))
          (string.eq (fmt.format "{:x?}" (& nested)) "[22, 5c, 7f]"))
        (return false)))
    (let
      [whole (bb.as-mut-bytes (&mut buf))]
      [middle (bb.bytes-mut-slice-view whole 1 7)]
      [nested (bb.bytes-mut-slice-view middle 4 3)]
      (bb.bytes-set! nested 1 (cast 255 : u8))
      (unless
        (and
          (string.eq (fmt.format "{:X?}" (& nested)) "[22, FF, 7F]")
          (string.eq (fmt.format "{:X?}" (&mut nested)) "[22, FF, 7F]")
          (= (bb.bytes-mut-ref nested 1) (cast 255 : u8)))
        (return false)))
    (and
      (string.eq (fmt.format "{:?}" (& buf)) "[1, 0, 9, 10, 13, 34, 255, 127]")
      (string.eq
        (fmt.format "{:?}" (&mut buf))
        "[1, 0, 9, 10, 13, 34, 255, 127]")
      (= (bb.len buf) 8)
      (>= (bb.capacity buf) 65))))

(define (ok? [result : fmt.FormatResult]) : bool
  (match result
    [(FormatOk) true]
    [_ false]))

(define retained-integer-evaluations : i64
  0)

(define (record-integer [value : i64]) : i64
  (+= retained-integer-evaluations 1)
  value)

(define (mixed-retained-ranges?) : bool
  (let
    [buf (bb.from-string "aZz")]
    [sink (text_buf.empty)]
    (let
      [range (bb.bytes-slice-view (bb.as-bytes buf) 1 2)]
      [plan
        (fmt.args
          "{count}/{named:x?}/{count}/{range:?}"
          (fmt.named count (record-integer 17))
          (fmt.named named range))]
      [expected "17/[5a, 7a]/17/[90, 122]"]
      (unless
        (and
          (string.eq (fmt.format plan) expected)
          (ok? (fmt.write! sink "{:?}" plan))
          (string.eq (text_buf.render sink) expected)
          (= retained-integer-evaluations 1))
        (return false)))
    (let
      [range (bb.bytes-mut-slice-view (bb.as-mut-bytes (&mut buf)) 1 2)]
      [plan
        (fmt.args
          "{count}/{named:X?}/{count}/{range:?}"
          (fmt.named count (record-integer 23))
          (fmt.named named range))]
      [expected "23/[5A, 7A]/23/[90, 122]"]
      (and
        (string.eq (fmt.format plan) expected)
        (string.eq (fmt.format plan) expected)
        (= retained-integer-evaluations 2)))))

(define (sinks?) : bool
  (let
    [buf
      (bb.push
        (bb.push (bb.push (bb.new) (cast 255 : u8)) (cast 0 : u8))
        (cast 9 : u8))]
    [empty (bb.new)]
    [binary (bb.with-capacity 128)]
    [text (text_buf.empty)]
    [before (profile.alloc-total)]
    [empty-result (fmt.write! binary "{:?}" empty)]
    [empty-allocated (- (profile.alloc-total) before)]
    [retained (fmt.args "{:x?}" (bb.as-bytes buf))]
    [writer-result (fmt.writeln! binary " {:#X?}" retained)]
    [owner-plan (fmt.args "{:x?}" buf)]
    [text-result (fmt.write! text "{:?}" owner-plan)]
    [expected "[ff, 0, 9]"]
    (unless
      (and
        (ok? empty-result)
        (= empty-allocated 0)
        (ok? writer-result)
        (ok? text-result)
        (string.eq (fmt.format retained) expected)
        (string.eq (fmt.format owner-plan) expected)
        (string.eq (bb.to-string binary) "[] [ff, 0, 9]\n")
        (string.eq (text_buf.render text) expected))
      (return false))
    (io.println retained)
    (let
      [view (bb.as-mut-bytes (&mut buf))]
      [mutable-plan (fmt.args "{:x?}" view)]
      (unless (string.eq (fmt.format mutable-plan) expected) (return false))
      (io.eprintln mutable-plan))
    true))

(define (main) : i64
  (cond
    [(not (goldens?)) 1]
    [(not (history?)) 2]
    [(not (sinks?)) 3]
    [(not (mixed-retained-ranges?)) 4]
    [else 42]))