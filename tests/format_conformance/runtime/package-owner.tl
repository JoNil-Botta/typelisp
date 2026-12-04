(import alpha.src.lib as alpha)
(import direct.src.lib as direct)
(import stdlib.byte_buf)
(import stdlib.debug)
(import stdlib.format)
(import stdlib.io)
(import stdlib.option)
(import stdlib.string)
(import (stdlib.option.option alpha.Other) as tags)

(defstruct Envelope
  (item alpha.Item))

(import (stdlib.debug.derive Envelope) as envelope-debug)
(import (stdlib.debug.derive tags.Option) as tag-debug)

(define (main) : i64
  (let
    [item (alpha.Item "parcel" 42)]
    [value (direct.make 7)]
    [envelope (Envelope (alpha.Item "nested" 15))]
    [tag (tags.Some (alpha.Other 42))]
    [empty : tags.Option tags.None]
    [args
      (format.args
        "{}|{}|{:?}|{:#X?}\n{:X?}/{:?}\n"
        item
        value
        item
        envelope
        tag
        empty)]
    [line (format.format args)]
    [writer (byte_buf.with-capacity 128)]
    (unless
      (string.eq
        line
        (format.format
          "{}|{}|{:?}|{:#X?}\n{:X?}/{:?}\n"
          item
          value
          item
          envelope
          tag
          empty))
      (return 1))
    (match (format.write! writer args)
      [(FormatErr _) (return 2)]
      [(FormatOk) unit])
    (unless (string.eq line (byte_buf.to-string writer)) (return 3))
    (io.print "{}" line)
    (io.print args)
    (io.eprint args)
    0))