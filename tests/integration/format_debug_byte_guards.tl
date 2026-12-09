(import stdlib.format as fmt)
(import stdlib.byte_buf as bb)
(import stdlib.string)

(define writes : i64
  0)
(define last-piece : i64
  0)

(define (observe [fail-at : i64] [piece : String]) : i64
  (+= writes 1)
  (set! last-piece (cast (string.char-at piece 0) : i64))
  (if (= writes fail-at)
    77
    0))

(define (context [depth : i64]) : fmt.DebugContext
  (fmt.DebugContext
    (fmt.DebugOptions
      (fmt.FormatOptions (cast 32 : char) 0 0 false false 0 false 0)
      fmt.DebugDecimal)
    depth
    0
    false))

(define (failed? [result : fmt.FormatResult]) : bool
  (match result
    [(FormatErr status) (= status 77)]
    [_ false]))

(define (opening-guards?) : bool
  ;; Any attempted byte read would trap on this malformed live extent.
  (let
    [buf (bb.ByteBuf (__tl_make-array u8 0) 1)]
    [elided (fmt.formatter-writer 0 observe)]
    [closed (fmt.Formatter observe 0 77)]
    [opening-fails (fmt.formatter-writer 2 observe)]
    (let
      [_elided-result (bb.debug (& buf) (&mut elided) (context 0))]
      unit)
    (unless (and (= writes 1) (= last-piece 46)) (return false))
    (unless
      (failed? (bb.debug (& buf) (&mut closed) (context 1)))
      (return false))
    (unless (= writes 1) (return false))
    (and
      (failed? (bb.debug (& buf) (&mut opening-fails) (context 1)))
      (= writes 2)
      (= last-piece 91))))

(define (element-guard?) : bool
  ;; The second logical byte would trap if evaluated after its separator fails.
  (let
    [buf (bb.ByteBuf (__tl_make-array u8 1) 2)]
    [sink (fmt.formatter-writer 3 observe)]
    (set! writes 0)
    (and
      (failed? (bb.debug (& buf) (&mut sink) (context 1)))
      (= writes 3)
      (= last-piece 44))))

(define (depth-edges?) : bool
  (let
    [formatter (fmt.formatter-writer 0 observe)]
    [sink (&mut formatter)]
    [buf (bb.from-string "a")]
    (set! writes 0)
    (fmt.debug-render-resolved! bb.ByteBuf buf sink (context 1))
    (unless (and (= writes 3) (= last-piece 93)) (return false))
    (set! writes 0)
    (fmt.debug-render-resolved! (& buf bb.ByteBuf) (& buf) sink (context 1))
    (unless (and (= writes 1) (= last-piece 46)) (return false))
    (let
      [view (bb.as-bytes buf)]
      (set! writes 0)
      (fmt.debug-render-resolved! (& buf bytes) view sink (context 1))
      (unless (and (= writes 1) (= last-piece 46)) (return false))
      (set! writes 0)
      (fmt.debug-render-resolved! (& buf bytes) view sink (context 2))
      (unless (and (= writes 3) (= last-piece 93)) (return false)))
    (let
      [view (bb.as-mut-bytes (&mut buf))]
      (set! writes 0)
      (fmt.debug-render-resolved! (&mut buf bytes) view sink (context 1))
      (unless (and (= writes 1) (= last-piece 46)) (return false))
      (set! writes 0)
      (fmt.debug-render-resolved! (&mut buf bytes) view sink (context 2))
      (and (= writes 3) (= last-piece 93)))))

(define (main) : i64
  (cond
    [(not (opening-guards?)) 1]
    [(not (element-guard?)) 2]
    [(not (depth-edges?)) 3]
    [else 42]))