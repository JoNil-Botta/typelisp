;; Exercise raw COFF inputs that public source builds cannot express, and
;; independently corrupt verified output while retaining the original claims.
(import linker_pe_static as linker)
(import linker_pe_verify as verify)
(import linker_pe_layout as layout)
(import linker_pe_imports as imp)
(import linker_static_graph as graph)
(import stdlib.byte_buf as buf)
(import stdlib.byte_le as le)
(import stdlib.process)
(import stdlib.io)
(import stdlib.string)
(import stdlib.iterator)

(define (rejected?
  [out : (&mut (__tl_dyn-array u8))]
  [s : (& imp.State)]
  [verified : (& linker.VerifiedImage)]
  [field : i64]
  [value : i64]) : bool
  (let
    [old (le.read-u32 out field)]
    (le.set-u32! out field value)
    (let
      [rejected
        (match (verify.verify
          out
          s
          verified.entry
          (& verified.tls)
          verified.thunk)
          [(Err _) true]
          [(Ok) false])]
      (le.set-u32! out field old)
      rejected)))

(define (mutations [object : (& str)]) : graph.Status
  (let
    [s (imp.new)]
    [verified
      (try (linker.resolve-image object (& (process.args-empty)) (&mut s)))]
    [raw (buf.to-array (buf.from-bytes (buf.as-bytes (& verified.bytes))))]
    [o layout.optional]
    (unless
      (and
        (rejected? (&mut raw) (& s) (& verified) (+ o 68) 0x01400003)
        (rejected? (&mut raw) (& s) (& verified) (+ layout.table 36) 0xe0000020)
        (rejected? (&mut raw) (& s) (& verified) (+ layout.table 24) 1)
        (rejected? (&mut raw) (& s) (& verified) (+ o 52) 1)
        (rejected? (&mut raw) (& s) (& verified) (+ o 16) 0)
        (rejected? (&mut raw) (& s) (& verified) (+ o 112 40) 4096))
      (return (Err "false PE mitigation or header claim accepted")))
    (for [i (iterator.range 0 (le.read-u16 (& raw) (+ layout.pe 6)))]
      (let
        [at (+ layout.table (* i 40))]
        [file (le.read-u32 (& raw) (+ at 20))]
        (cond
          [(verify.text? (& raw) at ".pdata")
            (unless
              (rejected? (&mut raw) (& s) (& verified) file 0)
              (return (Err "bad runtime function accepted")))]
          [(verify.text? (& raw) at ".xdata")
            (unless
              (rejected? (&mut raw) (& s) (& verified) file 0xff)
              (return (Err "bad unwind record accepted")))]
          [(verify.text? (& raw) at ".idata")
            (unless
              (rejected? (&mut raw) (& s) (& verified) file 0)
              (return (Err "bad import descriptor accepted")))]
          [(verify.text? (& raw) at ".rsrc")
            (let
              [entry (+ file 72)]
              [size (le.read-u32 (& raw) (+ entry 4))]
              [payload
                (+
                  file
                  (-
                    (le.read-u32 (& raw) entry)
                    (le.read-u32 (& raw) (+ at 12))))]
              (unless
                (rejected? (&mut raw) (& s) (& verified) (+ file 20) 0)
                (return (Err "bad resource tree accepted")))
              (unless
                (rejected? (&mut raw) (& s) (& verified) (+ entry 4) 1)
                (return (Err "one-byte manifest accepted")))
              (unless
                (rejected?
                  (&mut raw)
                  (& s)
                  (& verified)
                  (+ payload (- size 4))
                  0)
                (return (Err "corrupt manifest suffix accepted"))))]
          [(and (verify.text? (& raw) at ".rdata") (> verified.tls.address 0))
            (let
              [dir
                (+
                  file
                  (- verified.tls.address (le.read-u32 (& raw) (+ at 12))))]
              (unless
                (rejected? (&mut raw) (& s) (& verified) (+ dir 16) 0)
                (return (Err "bad TLS index accepted"))))]
          [else unit])))
    (Ok)))

(define (main) : i64
  (match (if (string.eq (io.arg 1) "--mutations")
    (mutations (io.arg 2))
    (let
      [libs (process.args-empty)]
      (when
        (> (io.arg-count) 3)
        (set! libs (process.args-cons (string.copy (io.arg 3)) libs)))
      (match (linker.link (io.arg 1) (& libs))
        [(or (Failed e) (NeedsHost e)) (graph.Status.Err e)]
        [(Linked image)
          (match (io.try-write-file (io.arg 2) (buf.as-bytes (& image.bytes)))
            [(ErrIoUnit e) (graph.Status.Err (io.error-message e))]
            [(OkIoUnit) (graph.Status.Ok)])])))
    [(Ok) 0]
    [(Err e)
      (io.stderr-write-line (buf.str-as-bytes (& e)))
      1]))