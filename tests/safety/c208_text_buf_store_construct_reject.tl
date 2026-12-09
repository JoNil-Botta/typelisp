;; #10958: safe code cannot build a dense store with forged owner handles or a
;; forged committed count.
(import stdlib.text_buf)

(define (main) : i64
  (let
    [store : text_buf.TextBufStringStore
      (text_buf.TextBufStringStore (__tl_make-array String 1) 8 4096 4096)]
    (text_buf.text-buf-store-capacity (& store))))