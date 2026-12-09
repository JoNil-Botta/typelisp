;; #10883: a forged TextBufBorrowed total length traps in `render` instead of
;; writing before the rendered buffer.
(import stdlib.string)
(import stdlib.text_buf_borrowed as tbb)

(define (main) : i64
  (let
    [victim : String (string.copy "VICTIMVICTIMVICTIM")]
    [src : String
      (string.copy
        "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA")]
    [b : (tbb.TextBufBorrowed src)
      (tbb.append-owned (tbb.single (& src)) (string.copy src))]
    [forged : (tbb.TextBufBorrowed src)
      (match b
        [(tbb.TextBufBorrowed chunks _) (tbb.TextBufBorrowed chunks 1)])]
    [out : String (tbb.render forged)]
    (if (string.eq victim "VICTIMVICTIMVICTIM")
      (string-length out)
      13)))