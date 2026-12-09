;; #10958: `text-buf-family-arena-owner-root` reads the header of the arena
;; handle it is given, so safe code cannot pass it an arbitrary integer.
(import stdlib.text_buf_family)

(define (main) : i64
  (let
    [root : i64 (text_buf_family.text-buf-family-arena-owner-root 4096)]
    (if (= root 0)
      0
      13)))