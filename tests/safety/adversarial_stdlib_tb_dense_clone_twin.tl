;; #7063 adversarial stdlib: a dense TextBuf chunk count inside the store copies and clones cleanly.
;; FINDING: `TextBufChunkDense store visible-count` is a public variant, so safe
;; code can pair a real store (32 slots) with visible-count 60. `append` takes
;; the slow path and copies `visible-count * stride` bytes out of the 32-slot
;; array (OOB heap read) into a 61-entry store; `clone-text-buf` then copies
;; the garbage String headers and segfaults. TextBuf.len (#10883) is not used.
;; Missing check: stdlib/text_buf_family.tl:176-214
;; `text-buf-store-copy-and-commit` (no `visible-count <= capacity` /
;; `<= store.len` check before the raw copy at :206-214).
;; Expected: trap. Actual: SIGSEGV (exit 139) at O0 and O2; with
;; visible-count <= 32 the same program exits 42.
(import stdlib.text_buf)

(define (main) : i64
  (let
    [b : text_buf.TextBuf
      (text_buf.append (text_buf.append (text_buf.empty) "aaaa") "bbbb")]
    [b2 : text_buf.TextBuf
      (text_buf.append (text_buf.append (text_buf.empty) "SECRET") "zz")]
    (match b.chunks
      [(text_buf.TextBufChunkDense store n)
        (let
          [g : text_buf.TextBuf
            (text_buf.append
              (text_buf.TextBuf (text_buf.TextBufChunkDense store 30) 8)
              "cc")]
          [c : text_buf.TextBuf (text_buf.clone-text-buf (& g))]
          42)]
      [_ 1])))