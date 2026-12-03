(import stdlib.debug)
(import stdlib.format)
(import stdlib.option)
(import stdlib.string)
(import stdlib.result)
(import (stdlib.option.option i64) as number)
(import (stdlib.option.option String) as text)
(import (stdlib.result.result i64 String) as outcome)

(defstruct Both
  (a number.Option)
  (b text.Option))

(import (stdlib.debug.derive Both) as first)
(import (stdlib.debug.derive (type (&mut p Both))) as mutable)
(import (stdlib.debug.derive (type (& q Both))) as shared)
(import (stdlib.debug.derive Both) as again)
(import (stdlib.debug.derive outcome.Result) as outcome-debug)

(define (main) : i64
  (let
    [both (Both (number.Some 10) (text.Some "ten"))]
    [empty (Both number.None text.None)]
    [answer : outcome.Result (outcome.Ok 15)]
    (if (and
      (string.eq
        (format.format "{:#?}" empty)
        "Both {\n    a: None,\n    b: None,\n}")
      (string.eq
        (format.format "{:?}/{:x?}/{:X?}/{:#X?}" answer answer answer answer)
        "Ok(15)/Ok(f)/Ok(F)/Ok(\n    0xF,\n)")
      (string.eq
        (format.format "{:X?}" both)
        "Both { a: Some(A), b: Some(\"ten\") }"))
      42
      1)))