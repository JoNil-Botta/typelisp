;; Build-only encoder: one Huffman model and one shared dictionary for the
;; catalog envelope.
;;
;; The frame images are tokenized under the compiler's fixed model to collect
;; symbol frequencies; the lengths below turn those into the envelope's stored
;; model, which compiler_lzss then uses to code the whole stream.
(import stdlib.string)
(import stdlib.byte_buf_core as buf)
(import compiler_lzss as lzss)
(import compiler_abort as abort)

;; Symbol frequencies: every context table's main symbols, the length symbols,
;; then the four distance buckets.
(defstruct CompilerEmbeddedStdlibTlciEncoderFrequencies
  (main (__tl_dyn-array i64))
  (length (__tl_dyn-array i64))
  (dist (__tl_dyn-array i64)))

(define (compiler-embedded-stdlib-tlci-encoder-frequencies) : CompilerEmbeddedStdlibTlciEncoderFrequencies
  (CompilerEmbeddedStdlibTlciEncoderFrequencies
    (__tl_make-array
      i64
      (* (lzss.compiler-lzss-contexts) (lzss.compiler-lzss-main-symbols)))
    (__tl_make-array i64 (lzss.compiler-lzss-length-symbols))
    (__tl_make-array
      i64
      (*
        (lzss.compiler-lzss-length-buckets)
        (lzss.compiler-lzss-distance-symbols)))))

(define (compiler-embedded-stdlib-tlci-encoder-bump
  [counts : (&mut counts (__tl_dyn-array i64))]
  [index : i64]) : unit
  (set! (array-ref counts index) (+ (array-ref counts index) 1)))

;; Count the symbols of one frame's tokens, with the literal context of each
;; token read from the frame's own bytes.
(define (compiler-embedded-stdlib-tlci-encoder-count!
  [frequencies
    : (&mut frequencies CompilerEmbeddedStdlibTlciEncoderFrequencies)]
  [source : (& str)]
  [history : i64]
  [tokens : (& tokens (__tl_dyn-array lzss.CompilerLzssToken))]) : unit
  (let
    [main-base : i64 (lzss.compiler-lzss-main-symbols)]
    [count : i64 (array-length tokens)]
    [index : i64 0]
    [position : i64 history]
    (while (< index count)
      (let
        [token : lzss.CompilerLzssToken (array-ref tokens index)]
        [previous : i64
          (if (> position 0)
            (cast (string.string-ref source (- position 1)) : i64)
            0)]
        [context : i64 (lzss.compiler-lzss-context previous position)]
        (compiler-embedded-stdlib-tlci-encoder-bump
          (&mut frequencies.main)
          (+ (* context main-base) token.symbol))
        (when
          (and
            (>= token.symbol (lzss.compiler-lzss-match-new))
            (< token.symbol (lzss.compiler-lzss-shortrep)))
          (compiler-embedded-stdlib-tlci-encoder-bump
            (&mut frequencies.length)
            (lzss.compiler-lzss-length-slot token.length))
          (when
            (= token.symbol (lzss.compiler-lzss-match-new))
            (compiler-embedded-stdlib-tlci-encoder-bump
              (&mut frequencies.dist)
              (+
                (*
                  (lzss.compiler-lzss-length-bucket token.length)
                  (lzss.compiler-lzss-distance-symbols))
                (lzss.compiler-lzss-distance-slot token.distance)))))
        (set! position (+ position token.length)))
      (set! index (+ index 1))))
  unit)

;; Optimal code lengths for one table, limited to the codec's maximum. Every
;; symbol keeps a frequency of at least one, so every symbol stays codable.
(define (compiler-embedded-stdlib-tlci-encoder-table-lengths
  [frequencies : (& frequencies (__tl_dyn-array i64))]
  [start : i64]
  [n : i64]) : (__tl_dyn-array i64)
  (let
    [max-bits : i64 (lzss.compiler-lzss-max-code-bits)]
    [nodes : i64 (* 2 n)]
    [weight : (__tl_dyn-array i64) (__tl_make-array i64 nodes)]
    [parent : (__tl_dyn-array i64) (__tl_make-array i64 nodes)]
    [alive : (__tl_dyn-array bool) (__tl_make-array bool nodes)]
    [lengths : (__tl_dyn-array i64) (__tl_make-array i64 n)]
    [index : i64 0]
    [next : i64 n]
    [open : i64 n]
    ;; Every node starts without a parent; the sentinel `nodes` ends the depth
    ;; walk at the root.
    (while (< index nodes)
      (set! (array-ref parent index) nodes)
      (set! index (+ index 1)))
    (set! index 0)
    (while (< index n)
      (set!
        (array-ref weight index)
        (+ (array-ref frequencies (+ start index)) 1))
      (set! (array-ref alive index) true)
      (set! index (+ index 1)))
    (while (> open 1)
      (let
        [first : i64 -1]
        [second : i64 -1]
        [cursor : i64 0]
        (while (< cursor next)
          (when
            (array-ref alive cursor)
            (if (or
              (= first -1)
              (< (array-ref weight cursor) (array-ref weight first)))
              (begin
                (set! second first)
                (set! first cursor))
              (if (or
                (= second -1)
                (< (array-ref weight cursor) (array-ref weight second)))
                (set! second cursor)
                unit)))
          (set! cursor (+ cursor 1)))
        (set!
          (array-ref weight next)
          (+ (array-ref weight first) (array-ref weight second)))
        (set! (array-ref parent first) next)
        (set! (array-ref parent second) next)
        (set! (array-ref alive first) false)
        (set! (array-ref alive second) false)
        (set! (array-ref alive next) true)
        (set! next (+ next 1))
        (set! open (- open 1))))
    (set! index 0)
    (while (< index n)
      (let
        [depth : i64 0]
        [cursor : i64 (array-ref parent index)]
        (while (< cursor next)
          (set! depth (+ depth 1))
          (set! cursor (array-ref parent cursor)))
        (set! (array-ref lengths index) depth))
      (set! index (+ index 1)))
    ;; Limit the code lengths: clamp the deep ones first, then lengthen the
    ;; cheapest short codes until the Kraft sum fits, which costs the least.
    (let
      [limit : i64 (shl 1 max-bits)]
      [total : i64 0]
      (set! index 0)
      (while (< index n)
        (when
          (> (array-ref lengths index) max-bits)
          (set! (array-ref lengths index) max-bits))
        (set! index (+ index 1)))
      (set! index 0)
      (while (< index n)
        (+= total (shl 1 (- max-bits (array-ref lengths index))))
        (set! index (+ index 1)))
      (while (> total limit)
        (let
          [pick : i64 -1]
          [cursor : i64 0]
          (while (< cursor n)
            (when
              (and
                (< (array-ref lengths cursor) max-bits)
                (or
                  (= pick -1)
                  (< (array-ref weight cursor) (array-ref weight pick))))
              (set! pick cursor))
            (set! cursor (+ cursor 1)))
          (when
            (= pick -1)
            (abort.compiler-abort
              "tl: embedded stdlib tlci encoder: cannot limit code lengths\n"))
          (-= total (shl 1 (- (- max-bits (array-ref lengths pick)) 1)))
          (set! (array-ref lengths pick) (+ (array-ref lengths pick) 1))))
      lengths)))

(define (compiler-embedded-stdlib-tlci-encoder-lengths
  [frequencies : (& frequencies CompilerEmbeddedStdlibTlciEncoderFrequencies)]) : (__tl_dyn-array
    i64)
  (let
    [contexts : i64 (lzss.compiler-lzss-contexts)]
    [main-symbols : i64 (lzss.compiler-lzss-main-symbols)]
    [length-symbols : i64 (lzss.compiler-lzss-length-symbols)]
    [distance-symbols : i64 (lzss.compiler-lzss-distance-symbols)]
    [buckets : i64 (lzss.compiler-lzss-length-buckets)]
    [length-start : i64 (* contexts main-symbols)]
    [distance-start : i64 (+ length-start length-symbols)]
    [lengths : (__tl_dyn-array i64)
      (__tl_make-array i64 (+ distance-start (* buckets distance-symbols)))]
    [context : i64 0]
    (while (< context contexts)
      (let
        [table
          (compiler-embedded-stdlib-tlci-encoder-table-lengths
            (& frequencies.main)
            (* context main-symbols)
            main-symbols)]
        [index : i64 0]
        (while (< index main-symbols)
          (set!
            (array-ref lengths (+ (* context main-symbols) index))
            (array-ref table index))
          (set! index (+ index 1))))
      (set! context (+ context 1)))
    (let
      [table
        (compiler-embedded-stdlib-tlci-encoder-table-lengths
          (& frequencies.length)
          0
          length-symbols)]
      [index : i64 0]
      (while (< index length-symbols)
        (set!
          (array-ref lengths (+ length-start index))
          (array-ref table index))
        (set! index (+ index 1))))
    (set! context 0)
    (while (< context buckets)
      (let
        [table
          (compiler-embedded-stdlib-tlci-encoder-table-lengths
            (& frequencies.dist)
            (* context distance-symbols)
            distance-symbols)]
        [index : i64 0]
        (while (< index distance-symbols)
          (set!
            (array-ref
              lengths
              (+ distance-start (* context distance-symbols) index))
            (array-ref table index))
          (set! index (+ index 1))))
      (set! context (+ context 1)))
    lengths))

;; The model's code lengths packed as the codec stores them: two 4-bit lengths
;; per byte, the even symbol in the low half.
(define (compiler-embedded-stdlib-tlci-encoder-spec
  [lengths : (& lengths (__tl_dyn-array i64))]) : String
  (let
    [out : buf.ByteBufBuilder (buf.byte-buf-builder-new)]
    [index : i64 0]
    [n : i64 (array-length lengths)]
    (while (< index n)
      (let
        [high : i64
          (if (< (+ index 1) n)
            (array-ref lengths (+ index 1))
            0)]
        (buf.byte-buf-builder-push
          (&mut out)
          (cast (+ (array-ref lengths index) (* 16 high)) : u8)))
      (set! index (+ index 2)))
    (buf.byte-buf-builder-to-string (& out))))

;; --- shared dictionary ---------------------------------------------------------
;; Byte strings that recur across many frames go into one dictionary that every
;; group is coded after. Each frame is cut into overlapping blocks; a block
;; scores the frames-but-one count of every sampled k-byte string it holds that
;; no chosen block holds yet, and the best block is taken until the dictionary
;; is full. The first choice is placed last, nearest the frames. The TLCI
;; catalog uses the block and k-byte widths below.
(define (compiler-embedded-stdlib-tlci-encoder-kmer-bytes) : i64
  12)

(define (compiler-embedded-stdlib-tlci-encoder-dictionary-block) : i64
  128)

(define (compiler-embedded-stdlib-tlci-encoder-kmer-slots) : i64
  1048573)

(define (compiler-embedded-stdlib-tlci-encoder-kmer-slot
  [image : (& image (__tl_dyn-array u8))]
  [at : i64]
  [k : i64]) : i64
  (let
    [hash : i64 0]
    [index : i64 0]
    (while (< index k)
      (set!
        hash
        (bit-and
          (+ (* hash 257) (cast (array-ref image (+ at index)) : i64))
          1099511627775))
      (set! index (+ index 1)))
    (% hash (compiler-embedded-stdlib-tlci-encoder-kmer-slots))))

;; The dictionary for the frames from `first` on, at most `size` bytes of
;; `block`-byte blocks scored by `k`-byte strings: the TLCI catalog trains on
;; its native frames (every frame but the surface), the embedded stdlib sources
;; on all of theirs.
(define (compiler-embedded-stdlib-tlci-encoder-dictionary
  [images : (& images (__tl_dyn-array (__tl_dyn-array u8)))]
  [first : i64]
  [size : i64]
  [block : i64]
  [k : i64]) : (__tl_dyn-array u8)
  (let
    [slots : i64 (compiler-embedded-stdlib-tlci-encoder-kmer-slots)]
    [count : i64 (array-length images)]
    [frequency : (__tl_dyn-array i64) (__tl_make-array i64 slots)]
    [last : (__tl_dyn-array i64) (__tl_make-array i64 slots)]
    [covered : (__tl_dyn-array u8) (__tl_make-array u8 slots)]
    [hashes : (__tl_dyn-array (__tl_dyn-array i64))
      (__tl_make-array (__tl_dyn-array i64) count)]
    [candidates : i64 0]
    [frame : i64 first]
    (while (< frame count)
      (let
        [image : (& images (__tl_dyn-array u8)) (& (array-ref images frame))]
        [positions : i64
          (if (>= (array-length image) k)
            (+ (- (array-length image) k) 1)
            0)]
        [row : (__tl_dyn-array i64) (__tl_make-array i64 positions)]
        [at : i64 0]
        (while (< at positions)
          (let
            [slot : i64
              (compiler-embedded-stdlib-tlci-encoder-kmer-slot image at k)]
            (set! (array-ref row at) slot)
            (when
              (!= (array-ref last slot) frame)
              (set! (array-ref last slot) frame)
              (set! (array-ref frequency slot) (+ (array-ref frequency slot) 1))))
          (set! at (+ at 1)))
        (when
          (>= (array-length image) block)
          (+= candidates (+ (/ (- (array-length image) block) (/ block 2)) 1)))
        (set! (array-ref hashes frame) row))
      (set! frame (+ frame 1)))
    (let
      [candidate-frame : (__tl_dyn-array i64) (__tl_make-array i64 candidates)]
      [candidate-start : (__tl_dyn-array i64) (__tl_make-array i64 candidates)]
      [wanted : i64 (/ size block)]
      [picks : (__tl_dyn-array i64) (__tl_make-array i64 wanted)]
      [picked : i64 0]
      [next : i64 0]
      (set! frame first)
      (while (< frame count)
        (let
          [start : i64 0]
          (while (<= (+ start block) (array-length (array-ref images frame)))
            (set! (array-ref candidate-frame next) frame)
            (set! (array-ref candidate-start next) start)
            (set! next (+ next 1))
            (set! start (+ start (/ block 2)))))
        (set! frame (+ frame 1)))
      (while (< picked wanted)
        (let
          [best : i64 -1]
          [best-score : i64 0]
          [candidate : i64 0]
          (while (< candidate candidates)
            (let
              [row : (& hashes (__tl_dyn-array i64))
                (& (array-ref hashes (array-ref candidate-frame candidate)))]
              [start : i64 (array-ref candidate-start candidate)]
              [score : i64 0]
              [at : i64 0]
              (while (<= at (- block k))
                (let
                  [slot : i64 (array-ref row (+ start at))]
                  (when
                    (= (array-ref covered slot) (cast 0 : u8))
                    (+= score (- (array-ref frequency slot) 1))))
                (set! at (+ at 4)))
              (when
                (> score best-score)
                (set! best candidate)
                (set! best-score score)))
            (set! candidate (+ candidate 1)))
          (if (< best 0)
            (set! wanted picked)
            (let
              [row : (& hashes (__tl_dyn-array i64))
                (& (array-ref hashes (array-ref candidate-frame best)))]
              [start : i64 (array-ref candidate-start best)]
              [at : i64 0]
              (while (<= at (- block k))
                (set!
                  (array-ref covered (array-ref row (+ start at)))
                  (cast 1 : u8))
                (set! at (+ at 1)))
              (set! (array-ref picks picked) best)
              (set! picked (+ picked 1))))))
      (let
        [out : buf.ByteBufBuilder (buf.byte-buf-builder-new)]
        [index : i64 picked]
        (while (> index 0)
          (set! index (- index 1))
          (let
            [candidate : i64 (array-ref picks index)]
            (buf.byte-buf-builder-append-array-range
              (&mut out)
              (& (array-ref images (array-ref candidate-frame candidate)))
              (array-ref candidate-start candidate)
              block)))
        (buf.byte-buf-builder-to-array (& out))))))