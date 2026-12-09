(import stdlib.io)
(import stdlib.string)

(define (main) : i64
  (let
    [output : String ""]
    (with-arena
      scratch
      (let
        [text (string.int->string 42)]
        (io.println "{:?} {} {:x?}" text text 255)
        (set! output text)))
    (string.string-length (& output))))