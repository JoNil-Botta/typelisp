;; #10883, #10986: safe code cannot rebuild a TextBufBorrowed with a forged
;; total length; the chunk list is sealed (the length check in `render` stays
;; as a backstop).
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