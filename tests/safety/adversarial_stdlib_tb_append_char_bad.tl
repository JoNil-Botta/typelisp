;; #7063 adversarial stdlib: TextBuf append-char rejects a non-printable byte.
(import stdlib.text_buf)
(import stdlib.string)

(define (main) : i64
  (string.string-length
    (&
      (text_buf.render
        (text_buf.append-char (text_buf.empty) (cast 200 : char))))))