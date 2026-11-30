;; dictionary.tl - Train the shared dictionary every embedded stdlib source
;; frame is coded after, over every embedded source as the compiler embeds it,
;; and write it to the payload module's sibling `.tlsd` file. With `measure`,
;; print the frame bytes each candidate size would cost instead.
(import compiler_embedded_stdlib as embedded)
(import compiler_embedded_stdlib_tlci_encoder as encoder)
(import compiler_lzss as lzss)
(import stdlib.byte_buf)
(import stdlib.io)
(import stdlib.str_cat)
(import stdlib.string)

;; Bytes of the trained dictionary, its block width and scoring k-byte width,
;; picked by `measure`: longer blocks than the TLCI catalog's keep more source
;; context together.
(define (embedded-stdlib-dictionary-bytes) : i64
  49152)

(define (embedded-stdlib-dictionary-block) : i64
  256)

(define (embedded-stdlib-dictionary-kmer-bytes) : i64
  16)

(define (embedded-stdlib-dictionary-sources [root : (& root str)]) : (__tl_dyn-array
    String)
  (let
    [count : i64 (embedded.compiler-embedded-stdlib-suffix-count)]
    [sources : (__tl_dyn-array String) (__tl_make-array String count)]
    [index : i64 0]
    (while (< index count)
      (set!
        (array-ref sources index)
        (embedded.compiler-embedded-stdlib-payload-source
          (byte_buf.to-string
            (io.read-file
              (str_cat.str-cat
                (string.copy root)
                "/"
                (embedded.compiler-embedded-stdlib-suffix-at index))))))
      (set! index (+ index 1)))
    sources))

(define (embedded-stdlib-dictionary-train
  [sources : (& sources (__tl_dyn-array String))]
  [size : i64]) : String
  (let
    [count : i64 (array-length sources)]
    [images : (__tl_dyn-array (__tl_dyn-array u8))
      (__tl_make-array (__tl_dyn-array u8) count)]
    [index : i64 0]
    (while (< index count)
      (set!
        (array-ref images index)
        (byte_buf.to-array
          (byte_buf.from-string (string.copy (& (array-ref sources index))))))
      (set! index (+ index 1)))
    (byte_buf.to-string
      (byte_buf.from-array
        (encoder.compiler-embedded-stdlib-tlci-encoder-dictionary
          (& images)
          0
          size
          (embedded-stdlib-dictionary-block)
          (embedded-stdlib-dictionary-kmer-bytes))))))

;; The dictionary frame plus every source frame coded after `dictionary`.
(define (embedded-stdlib-dictionary-cost
  [sources : (& sources (__tl_dyn-array String))]
  [dictionary : (& dictionary str)]) : i64
  (let
    [frame : String (lzss.compiler-lzss-encode "" dictionary)]
    [total : i64 (string.string-length (& frame))]
    [index : i64 0]
    (while (< index (array-length sources))
      (let
        [coded : String
          (lzss.compiler-lzss-encode dictionary (& (array-ref sources index)))]
        (+= total (string.string-length (& coded))))
      (set! index (+ index 1)))
    total))

(define (main) : i64
  (if (or (< (io.arg-count) 3) (> (io.arg-count) 4))
    (begin
      (io.print-error
        "usage: dictionary <stdlib-root> <output.tlsd> [measure]\n")
      2)
    (let
      [sources : (__tl_dyn-array String)
        (embedded-stdlib-dictionary-sources (& (io.arg 1)))]
      (if (= (io.arg-count) 4)
        (let
          [index : i64 0]
          (while (<= index 6)
            (let
              [size : i64 (* index 16384)]
              [dictionary : String
                (embedded-stdlib-dictionary-train (& sources) size)]
              [frame : String (lzss.compiler-lzss-encode "" (& dictionary))]
              [line : String
                (str_cat.str-cat
                  (string.int->string size)
                  "\t"
                  (string.int->string
                    (embedded-stdlib-dictionary-cost (& sources) (& dictionary)))
                  "\t"
                  (string.int->string (string.string-length (& frame))))]
              (io.stdout-write-line (byte_buf.str-as-bytes (& line))))
            (set! index (+ index 1)))
          0)
        (let
          [dictionary : String
            (embedded-stdlib-dictionary-train
              (& sources)
              (embedded-stdlib-dictionary-bytes))]
          (io.write-file (& (io.arg 2)) (byte_buf.str-as-bytes (& dictionary)))
          0)))))