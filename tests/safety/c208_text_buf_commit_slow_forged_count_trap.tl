;; #10948: the public cold commit helper bounds a caller's chunk count by the
;; store's own slots, whatever capacity the caller passes.
(import stdlib.text_buf)

(define (main) : i64
  (let
    [store : (Box text_buf.TextBufStringStore) (text_buf.text-buf-store-new)]
    [next : (Box text_buf.TextBufStringStore)
      (text_buf.text-buf-store-commit-slow store 1000 "x" 4096)]
    (text_buf.text-buf-store-capacity (& (deref next)))))