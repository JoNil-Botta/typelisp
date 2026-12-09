;: Controls for checked text sizes: a TextBuf append that lands exactly on i64
;: max succeeds, and the guarded concatenations keep their results.
(import stdlib.string)
(import stdlib.text_buf)

(define (main) : i64
  (let
    [max-size : i64 9223372036854775807]
    [near : text_buf.TextBuf
      (text_buf.TextBuf (text_buf.text-buf-empty-chunks) (- max-size 1))]
    [at-max : text_buf.TextBuf (text_buf.append near "x")]
    [left : text_buf.TextBuf (text_buf.append (text_buf.empty) "ab")]
    [right : text_buf.TextBuf (text_buf.append (text_buf.empty) "cd")]
    [joined : text_buf.TextBuf (text_buf.append-buffer left right)]
    [parts : (Array String 3) (array "a" "" "bc")]
    (if (and
      (= (text_buf.length (& at-max)) max-size)
      (= (text_buf.length (& joined)) 4)
      (string.eq (text_buf.render joined) "abcd")
      (string.eq (string.concat3 "a" "" "bc") "abc")
      (string.eq (string.concat4 "a" "b" "" "c") "abc")
      (string.eq (string.concat5 "a" "b" "c" "d" "") "abcd")
      (string.eq (string.concat3-borrowed "a" "b" "c") "abc")
      (string.eq (string.concat4-borrowed "a" "b" "c" "d") "abcd")
      (string.eq (string.concat5-borrowed "a" "b" "c" "d" "e") "abcde")
      (string.eq (string.concat-all (& parts)) "abc")
      (string.eq (string.concat3 "" "" "") ""))
      0
      1)))