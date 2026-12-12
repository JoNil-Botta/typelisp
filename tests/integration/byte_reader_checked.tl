;; Dispatch through the public functions so the trap cases check the original
;; array location even when the prebuilt optimizer can inline a direct call.
(import stdlib.byte_le as le)
(import stdlib.byte_reader as br)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.string)

(define (read! [r : (&mut br.ByteReader)] [width : i64]) : i64
  (let
    [read-field : (-> (&mut br.ByteReader) i64)
      (match width
        [1 br.read-u8!]
        [2 br.read-u16!]
        [4 br.read-u32!]
        [_ br.read-u64!])]
    (read-field r)))

(define (reference [r : (& br.ByteReader)] [width : i64]) : i64
  (let
    [value : i64 0]
    (for [i (iterator.range 0 width)]
      (let
        [byte : u8 (array-ref r.bytes (+ r.offset i))]
        (set! value (bit-or value (shl (cast byte : i64) (* 8 i))))))
    value))

(define (failed?
  [r : (&mut br.ByteReader)]
  [width : i64]
  [code : i64]
  [message : String]) : bool
  (let
    [start : i64 r.offset]
    [work : i64 r.work]
    (unless (= (read! r width) 0) (return false))
    ;; Replenishing the budget must not allow a retry or replace the failure.
    (set! r.max-work br.unlimited-work)
    (and
      (= (br.read-u8! r) 0)
      (not r.ok?)
      (= r.offset start)
      (= r.work work)
      (= r.error-offset start)
      (= r.error-code code)
      (string.eq r.error-message message))))

(define (check-width [width : i64]) : bool
  (let
    [r : br.ByteReader (br.new (__tl_make-array u8 15) br.unlimited-work)]
    [prior : i64 (- br.unlimited-work width)]
    (for [seed (iterator.range 0 256)]
      (for [i (iterator.range 0 15)]
        (set! (array-ref r.bytes i) (cast (+ seed (* 71 i)) : u8)))
      (for [start (iterator.range 0 8)]
        (set! r.offset start)
        (set! r.end (+ start width))
        (set! r.work prior)
        (let
          [expected : i64 (reference (& r) width)]
          (unless
            (and
              (= (read! (&mut r) width) expected)
              (br.at-end? (& r))
              (= r.work br.unlimited-work))
            (return false)))))
    (for [room (iterator.range 0 (+ width 1))]
      (for [budget (iterator.range -1 (+ width 1))]
        (let
          [short : br.ByteReader (br.new (__tl_make-array u8 9) budget)]
          (set! short.offset 1)
          (set! short.end (+ 1 room))
          (unless
            (cond
              [(< room width)
                (failed?
                  (&mut short)
                  width
                  br.error-truncated
                  "byte reader: input is truncated")]
              [(< budget width)
                (failed?
                  (&mut short)
                  width
                  br.error-work-limit
                  "byte reader: work limit exceeded")]
              [else
                (and
                  (= (read! (&mut short) width) 0)
                  (br.at-end? (& short))
                  (= short.work width))])
            (return false)))))
    true))

(define (check-writes) : bool
  (unless
    (and
      (= (comptime (align-of (type (Array u8 4)))) 1)
      (= (comptime (align-of (type (Array u8 8)))) 1))
    (return false))
  (for [start (iterator.range 1 9)]
    (let
      [r : br.ByteReader (br.new (__tl_make-array u8 17) 8)]
      [value : i64 -8613303242770686516] ;; 0x88776655ffeeddcc
      (set! r.offset start)
      (le.set-u64! (&mut r.bytes) start value)
      (unless
        (and
          (= (array-ref r.bytes (- start 1)) 0)
          (= (array-ref r.bytes (+ start 8)) 0)
          (= (reference (& r) 8) value)
          (= (le.read-u32 (& r.bytes) start) 4293844428)
          (= (le.read-u32 (& r.bytes) (+ start 4)) 2289526357)
          (= (br.read-u64! (&mut r)) value))
        (return false))))
  true)

(define (check-forged) : bool
  (let
    [max : i64 br.unlimited-work]
    [r : br.ByteReader (br.new (__tl_make-array u8 0) 0)]
    (set! r.end max)
    ;; Even an overstated end must report a depleted budget before loading.
    (unless
      (failed?
        (&mut r)
        4
        br.error-work-limit
        "byte reader: work limit exceeded")
      (return false))
    (let
      [past : br.ByteReader (br.new (__tl_make-array u8 8) max)]
      (set! past.work (- max 3))
      (unless
        (failed?
          (&mut past)
          4
          br.error-work-limit
          "byte reader: work limit exceeded")
        (return false)))
    ;; Two malformed endpoints, then each short tail at the integer limit.
    (for [room (iterator.range -2 8)]
      (let
        [bad : br.ByteReader (br.new (__tl_make-array u8 0) max)]
        (set! bad.end max)
        (match room
          [-2 (set! bad.end -9223372036854775808)]
          [-1 (set! bad.offset -1)]
          [_ (set! bad.offset (- max room))])
        (unless
          (failed?
            (&mut bad)
            8
            br.error-truncated
            "byte reader: input is truncated")
          (return false))))
    (let
      [cursor : br.ByteReader (br.new (__tl_make-array u8 0) max)]
      (set! cursor.end max)
      (set! cursor.offset 1)
      (and
        (br.consume! (&mut cursor) 0)
        (br.consume! (&mut cursor) (- max 1))
        (not (br.consume! (&mut cursor) max))
        (= cursor.error-code br.error-truncated)
        (= cursor.error-offset 1)
        (= cursor.offset 1)
        (= cursor.work (- max 1))))))

(define (main) : i64
  (let
    [mode : i64 (string.>int (io.arg 1))]
    [r : br.ByteReader (br.new (__tl_make-array u8 8) br.unlimited-work)]
    (match mode
      [0
        (if (and
          (check-width 1)
          (check-width 2)
          (check-width 4)
          (check-width 8)
          (check-writes)
          (check-forged))
          42
          1)]
      [-1 (le.read-u32 (& r.bytes) -1)]
      [-2 (le.read-u32 (& r.bytes) br.unlimited-work)]
      [width
        (set! r.end br.unlimited-work)
        (set! r.offset (- 9 width))
        (read! (&mut r) width)])))