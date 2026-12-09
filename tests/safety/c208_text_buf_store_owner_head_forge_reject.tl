;; #10958: a dense store's arena owner handles are opaque, so safe code cannot
;; retarget a store to the current arena and commit into it in place.
(import stdlib.text_buf)

(define (main) : i64
  (let
    [store : (Box text_buf.TextBufStringStore) (text_buf.text-buf-store-new)]
    (set! (deref store).owner-head 4096)
    0))