;# Internal field readers and checked payload assembly for the SSH message codecs.
;# Spans always index the single byte view supplied by the caller.
(import stdlib.byte_buf as buf)
(import stdlib.ssh_wire_core as wire)
(import stdlib.string_utf8 as utf8)
(import stdlib.iterator)

;: Invalid RFC 3629 encoding in a field that requires UTF-8.
(define error-utf8 : i64
  18)

;: The caller’s current protocol transition does not permit this message.
(define error-context : i64
  19)

;: A value violates its message field grammar.
(define error-field : i64
  20)

;: Consume the bounded remainder as an opaque span.
(define (rest! [d : (&mut wire.SshDecoder)]) : wire.SshSpan
  (let
    [n (wire.decoder-remaining d)]
    [at (wire.decoder-take! d n)]
    (wire.SshSpan at n)))

;: Read a bounded UTF-8 field, retaining its original byte span.
(define (text! [d : (&mut wire.SshDecoder)] [v : (& bytes)] [max : i64]) : wire.SshSpan
  (let
    [s (wire.decoder-string! d v max)]
    (unless
      d.failed
      (let
        [text (buf.bytes-to-string (wire.span-bytes v (& s)))]
        (match (utf8.validate (& text))
          [(Invalid e)
            (wire.decoder-fail! d error-utf8 (+ s.start e.failure-offset))]
          [(Valid) unit])))
    s))

;: Read one nonempty SSH name of at most 64 printable non-comma ASCII bytes.
(define (name! [d : (&mut wire.SshDecoder)] [v : (& bytes)] [max : i64]) : wire.SshSpan
  (let
    [s
      (wire.decoder-string!
        d
        v
        (if (< max wire.max-name-bytes)
          max
          wire.max-name-bytes))]
    (when (= s.count 0) (wire.decoder-fail! d error-field s.start))
    (for [i (iterator.range 0 s.count)]
      (unless
        (wire.name-byte? (cast (buf.bytes-ref v (+ s.start i)) : i64))
        (wire.decoder-fail! d error-field (+ s.start i))))
    s))

;: The writer first measures and validates all spans and lengths. It then
;: writes into an exactly sized buffer, without growing caller-owned output.
(defstruct Writer
  (out buf.ByteBuf)
  (size i64)
  (max i64)
  (emit bool)
  (failed bool)
  (error wire.SshWireError))

;: Retain the first writer failure and its output offset.
(define (reject! [w : (&mut Writer)] [code : i64]) : unit
  (unless
    w.failed
    (set! w.failed true)
    (set! w.error (wire.SshWireError code w.size))))

;: Reserve a field in the current size budget. Return true when bytes should be written.
(define (room! [w : (&mut Writer)] [n : i64]) : bool
  (when (or (< n 0) (> n (- w.max w.size))) (reject! w wire.error-length-range))
  (unless w.failed (set! w.size (+ w.size n)))
  (and w.emit (not w.failed)))

;: Write a one-byte discriminant or a four-byte network-order unsigned integer.
(define (integer! [w : (&mut Writer)] [value : i64] [width : i64]) : unit
  (when
    (or
      (< value 0)
      (>
        value
        (if (= width 1)
          255
          wire.max-uint32)))
    (reject! w error-field))
  (when
    (room! w width)
    (for [i (iterator.range 0 width)]
      (set!
        (array-ref w.out.slots w.out.len)
        (cast (shr value (* 8 (- (- width 1) i))) : u8))
      (set! w.out.len (+ w.out.len 1)))))

;: Emit canonical RFC 4251 FALSE or TRUE.
(define (flag! [w : (&mut Writer)] [value : bool]) : unit
  (integer!
    w
    (if value
      1
      0)
    1))

;: Write a checked source span with an optional SSH string length prefix.
(define (part!
  [w : (&mut Writer)]
  [v : (& bytes)]
  [s : (& wire.SshSpan)]
  [prefix : bool]
  [max : i64]) : unit
  (when
    (or
      (< s.start 0)
      (> s.start (buf.bytes-length v))
      (< s.count 0)
      (> s.count (- (buf.bytes-length v) s.start))
      (> s.count max))
    (reject! w wire.error-length-range))
  (when prefix (integer! w s.count 4))
  (when (room! w s.count) (wire.buffer-append! (&mut w.out) v s.start s.count)))

;: Write a fixed protocol name as an SSH string.
(define (literal! [w : (&mut Writer)] [value : String] [max : i64]) : unit
  (let
    [v (buf.str-as-bytes (& value))]
    (part! w v (& (wire.SshSpan 0 (buf.bytes-length v))) true max)))

;: Check source bounds using subtraction before computing an end offset.
(define (valid-span? [v : (& bytes)] [s : (& wire.SshSpan)]) : bool
  (and
    (>= s.start 0)
    (<= s.start (buf.bytes-length v))
    (>= s.count 0)
    (<= s.count (- (buf.bytes-length v) s.start))))