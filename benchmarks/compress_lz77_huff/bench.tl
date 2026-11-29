;# benchmarks/compress_lz77_huff/bench.tl - DEFLATE-style LZ77 + canonical Huffman.
;#
;# Equivalent to benchmarks/compress_lz77_huff/baseline.c. Generates a deterministic
;# ~64 KB structured byte buffer (repeating phrases/records, short-period runs for
;# overlapping copies, and mixed binary payloads). Each round perturbs record tags,
;# runs a DEFLATE-style LZ77 hash-chain match finder (4096-entry u16 head table,
;# 32768-entry u16 chain table), builds length-limited (<= 12-bit) canonical Huffman
;# codes for literal/length (286 symbols) and distance (30 symbols), encodes to an
;# LSB-first variable-length bitstream, decodes via 4096-entry u16 lookup tables and
;# overlapping byte copies, asserts byte-exact roundtrip and non-trivial compression
;# ratio, and prints a wrapping 64-bit FNV-1a checksum of compressed + decoded bytes.
(import stdlib.io)
(import stdlib.string)
(import stdlib.vector)
(import (vector.vector u8 core) as u8vec)
(import (vector.vector u16 core) as u16vec)

(define lz-hash-basis : u64
  0xcbf29ce484222325)
(define lz-hash-prime : u64
  1099511628211)
(define lz-len-base : (Array u16 29)
  (array
    3
    4
    5
    6
    7
    8
    9
    10
    11
    13
    15
    17
    19
    23
    27
    31
    35
    43
    51
    59
    67
    83
    99
    115
    131
    163
    195
    227
    258))
(define lz-len-extra : (Array u8 29)
  (array 0 0 0 0 0 0 0 0 1 1 1 1 2 2 2 2 3 3 3 3 4 4 4 4 5 5 5 5 0))
(define lz-dist-base : (Array u16 30)
  (array
    1
    2
    3
    4
    5
    7
    9
    13
    17
    25
    33
    49
    65
    97
    129
    193
    257
    385
    513
    769
    1025
    1537
    2049
    3073
    4097
    6145
    8193
    12289
    16385
    24577))
(define lz-dist-extra : (Array u8 30)
  (array 0 0 0 0 1 1 2 2 3 3 4 4 5 5 6 6 7 7 8 8 9 9 10 10 11 11 12 12 13 13))

(define (lz-mix [h : u64] [v : u64]) : u64
  (* (bit-xor h v) lz-hash-prime))

(define (lz-hash3 [src : (& (Slice u8))] [pos : i64]) : i64
  (let
    [v : u32
      (bit-or
        (shl (cast (array-ref src pos) : u32) 16)
        (shl (cast (array-ref src (+ pos 1)) : u32) 8)
        (cast (array-ref src (+ pos 2)) : u32))]
    (cast (shr (* v 0x1e35a7bd) 20) : i64)))

(define (lz-len-code [mlen : i64]) : i64
  (if (= mlen 258)
    28
    (let
      [lo : i64 0]
      [hi : i64 27]
      (while (< lo hi)
        (let
          [mid : i64 (shr (+ lo hi 1) 1)]
          (if (<= (cast (array-ref lz-len-base mid) : i64) mlen)
            (set! lo mid)
            (set! hi (- mid 1)))))
      lo)))

(define (lz-dist-code [dist : i64]) : i64
  (let
    [lo : i64 0]
    [hi : i64 29]
    (while (< lo hi)
      (let
        [mid : i64 (shr (+ lo hi 1) 1)]
        (if (<= (cast (array-ref lz-dist-base mid) : i64) dist)
          (set! lo mid)
          (set! hi (- mid 1)))))
    lo))

(define (lz-bit-reverse [code : u16] [bits : i64]) : u16
  (let
    [c : u16 code]
    [rev : u16 0]
    [i : i64 0]
    (while (< i bits)
      (set! rev (bit-or (shl rev 1) (bit-and c 1)))
      (set! c (shr c 1))
      (set! i (+ i 1)))
    rev))

(define (lz-heap-push! [heap : (&mut (Array u64 286))] [size : i64] [val : u64]) : i64
  (set! (array-ref heap size) val)
  (let
    [i : i64 size]
    (while (> i 0)
      (let
        [p : i64 (shr (- i 1) 1)]
        [pv : u64 (array-ref heap p)]
        (if (> pv (array-ref heap i))
          (begin
            (set! (array-ref heap p) (array-ref heap i))
            (set! (array-ref heap i) pv)
            (set! i p))
          (break)))))
  (+ size 1))

(define (lz-heap-pop! [heap : (&mut (Array u64 286))] [size : i64]) : u64
  (let
    [top : u64 (array-ref heap 0)]
    [last : i64 (- size 1)]
    [i : i64 0]
    (set! (array-ref heap 0) (array-ref heap last))
    (while true
      (let
        [l : i64 (+ (* i 2) 1)]
        [r : i64 (+ l 1)]
        [best : i64 i]
        (when
          (and (< l last) (< (array-ref heap l) (array-ref heap best)))
          (set! best l))
        (when
          (and (< r last) (< (array-ref heap r) (array-ref heap best)))
          (set! best r))
        (when (= best i) (break))
        (let
          [tmp : u64 (array-ref heap i)]
          (set! (array-ref heap i) (array-ref heap best))
          (set! (array-ref heap best) tmp)
          (set! i best))))
    top))

(define (lz-build-lengths
  [freqs : (& (Slice u32))]
  [num-syms : i64]
  [lens : (&mut (Slice u8))]) : unit
  (let
    [heap : (Array u64 286) (make-array u64 286)]
    [parent : (Array u16 576) (make-array u16 576)]
    [depth : (Array u8 576) (make-array u8 576)]
    [order : (Array u16 286) (make-array u16 286)]
    [bl-count : (Array i32 13) (make-array i32 13)]
    [hsize : i64 0]
    [active : i64 0]
    [s : i64 0]
    (while (< s num-syms)
      (set! (array-ref lens s) 0)
      (let
        [f : u32 (array-ref freqs s)]
        (when
          (> f 0)
          (set!
            hsize
            (lz-heap-push!
              (&mut heap)
              hsize
              (bit-or (shl (cast f : u64) 16) (cast s : u64))))
          (set! (array-ref order active) (cast s : u16))
          (set! active (+ active 1))))
      (set! s (+ s 1)))
    (cond
      [(= active 0) (set! (array-ref lens 0) 1)]
      [(= active 1) (set! (array-ref lens (cast (array-ref order 0) : i64)) 1)]
      [else
        (let
          [next-node : i64 num-syms]
          (while (> hsize 1)
            (let
              [k1 : u64 (lz-heap-pop! (&mut heap) hsize)]
              [k2 : u64 0]
              (set! hsize (- hsize 1))
              (set! k2 (lz-heap-pop! (&mut heap) hsize))
              (set! hsize (- hsize 1))
              (let
                [n1 : i64 (cast (bit-and k1 65535) : i64)]
                [n2 : i64 (cast (bit-and k2 65535) : i64)]
                [fsum : u64 (+ (shr k1 16) (shr k2 16))]
                (set! (array-ref parent n1) (cast next-node : u16))
                (set! (array-ref parent n2) (cast next-node : u16))
                (set! (array-ref parent next-node) 65535)
                (set!
                  hsize
                  (lz-heap-push!
                    (&mut heap)
                    hsize
                    (bit-or (shl fsum 16) (cast next-node : u64))))
                (set! next-node (+ next-node 1)))))
          (set! (array-ref depth (- next-node 1)) 0)
          (let
            [idx : i64 (- next-node 2)]
            (while (>= idx 0)
              (when
                (or (>= idx num-syms) (> (array-ref freqs idx) 0))
                (let
                  [p : i64 (cast (array-ref parent idx) : i64)]
                  (when
                    (!= p 65535)
                    (set! (array-ref depth idx) (+ (array-ref depth p) 1)))))
              (set! idx (- idx 1)))))
        (let
          [i : i64 0]
          [kraft : i64 0]
          (while (< i active)
            (let
              [sym : i64 (cast (array-ref order i) : i64)]
              [d : i64 (cast (array-ref depth sym) : i64)]
              (when (> d 12) (set! d 12))
              (set! (array-ref bl-count d) (+ (array-ref bl-count d) 1))
              (set! kraft (+ kraft (shl 1 (- 12 d)))))
            (set! i (+ i 1)))
          (while (> kraft 4096)
            (let
              [b : i64 11]
              (while (> b 0)
                (when
                  (> (array-ref bl-count b) 0)
                  (set! (array-ref bl-count b) (- (array-ref bl-count b) 1))
                  (set!
                    (array-ref bl-count (+ b 1))
                    (+ (array-ref bl-count (+ b 1)) 1))
                  (set! kraft (- kraft (shl 1 (- 11 b))))
                  (break))
                (set! b (- b 1)))))
          (while (< kraft 4096)
            (let
              [b : i64 2]
              (while (<= b 12)
                (let
                  [add : i64 (shl 1 (- 12 b))]
                  (when
                    (and (> (array-ref bl-count b) 0) (<= (+ kraft add) 4096))
                    (set! (array-ref bl-count b) (- (array-ref bl-count b) 1))
                    (set!
                      (array-ref bl-count (- b 1))
                      (+ (array-ref bl-count (- b 1)) 1))
                    (set! kraft (+ kraft add))
                    (break)))
                (set! b (+ b 1))))))
        (let
          [i : i64 1]
          (while (< i active)
            (let
              [key-sym : u16 (array-ref order i)]
              [key-f : u32 (array-ref freqs (cast key-sym : i64))]
              [j : i64 (- i 1)]
              (while (>= j 0)
                (let
                  [cur-sym : u16 (array-ref order j)]
                  [cur-f : u32 (array-ref freqs (cast cur-sym : i64))]
                  (if (or
                    (< cur-f key-f)
                    (and (= cur-f key-f) (> cur-sym key-sym)))
                    (begin
                      (set! (array-ref order (+ j 1)) cur-sym)
                      (set! j (- j 1)))
                    (break))))
              (set! (array-ref order (+ j 1)) key-sym))
            (set! i (+ i 1))))
        (let
          [pos : i64 0]
          [b : i64 1]
          (while (<= b 12)
            (let
              [cnt : i32 (array-ref bl-count b)]
              [k : i32 0]
              (while (< k cnt)
                (set!
                  (array-ref lens (cast (array-ref order pos) : i64))
                  (cast b : u8))
                (set! pos (+ pos 1))
                (set! k (+ k 1))))
            (set! b (+ b 1))))])))

(define (lz-build-canonical
  [lens : (& (Slice u8))]
  [num-syms : i64]
  [codes : (&mut (Slice u16))]
  [table : (&mut (Slice u16))]
  [fill-table : bool]) : unit
  (let
    [bl-count : (Array u16 13) (make-array u16 13)]
    [next-code : (Array u16 13) (make-array u16 13)]
    [s : i64 0]
    [b : i64 1]
    [code : u16 0]
    (while (< s num-syms)
      (let
        [l : i64 (cast (array-ref lens s) : i64)]
        (when
          (> l 0)
          (set! (array-ref bl-count l) (+ (array-ref bl-count l) 1))))
      (set! s (+ s 1)))
    (while (<= b 12)
      (set! code (shl (+ code (array-ref bl-count (- b 1))) 1))
      (set! (array-ref next-code b) code)
      (set! b (+ b 1)))
    (when
      fill-table
      (let
        [t : i64 0]
        (while (< t 4096)
          (set! (array-ref table t) 0)
          (set! t (+ t 1)))))
    (set! s 0)
    (while (< s num-syms)
      (let
        [l : i64 (cast (array-ref lens s) : i64)]
        (if (= l 0)
          (set! (array-ref codes s) 0)
          (let
            [c : u16 (array-ref next-code l)]
            [rev : u16 (lz-bit-reverse c l)]
            (set! (array-ref next-code l) (+ c 1))
            (set! (array-ref codes s) rev)
            (when
              fill-table
              (let
                [entry : u16 (cast (bit-or (shl s 4) l) : u16)]
                [step : i64 (shl 1 l)]
                [idx : i64 (cast rev : i64)]
                (while (< idx 4096)
                  (set! (array-ref table idx) entry)
                  (set! idx (+ idx step))))))))
      (set! s (+ s 1)))))

(define (lz-lz77-encode
  [src : (& (Slice u8))]
  [n : i64]
  [head : (&mut (Slice u16))]
  [prev : (&mut (Slice u16))]
  [tok-sym : (&mut (Slice u16))]
  [tok-dist : (&mut (Slice u16))]
  [ll-freq : (&mut (Slice u32))]
  [dist-freq : (&mut (Slice u32))]) : i64
  (let
    [i : i64 0]
    [pos : i64 0]
    [tok-cnt : i64 0]
    (while (< i 4096)
      (set! (array-ref head i) 0)
      (set! i (+ i 1)))
    (set! i 0)
    (while (< i 286)
      (set! (array-ref ll-freq i) 0)
      (set! i (+ i 1)))
    (set! i 0)
    (while (< i 30)
      (set! (array-ref dist-freq i) 0)
      (set! i (+ i 1)))
    (while (< pos n)
      (let
        [best-len : i64 0]
        [best-dist : i64 0]
        (when
          (<= (+ pos 3) n)
          (let
            [h : i64 (lz-hash3 src pos)]
            [cur : i64 (cast (array-ref head h) : i64)]
            [max-len : i64 (- n pos)]
            [chain : i64 0]
            (when (> max-len 258) (set! max-len 258))
            (set! (array-ref prev (bit-and pos 32767)) (array-ref head h))
            (set! (array-ref head h) (cast (+ pos 1) : u16))
            (while (and (> cur 0) (< chain 32))
              (let
                [cand : i64 (- cur 1)]
                [dist : i64 (- pos cand)]
                (when (or (<= dist 0) (> dist 32768)) (break))
                (when
                  (and
                    (=
                      (array-ref src (+ cand best-len))
                      (array-ref src (+ pos best-len)))
                    (= (array-ref src cand) (array-ref src pos)))
                  (let
                    [mlen : i64 1]
                    (while (and
                      (< mlen max-len)
                      (=
                        (array-ref src (+ cand mlen))
                        (array-ref src (+ pos mlen))))
                      (set! mlen (+ mlen 1)))
                    (when
                      (and (>= mlen 3) (> mlen best-len))
                      (set! best-len mlen)
                      (set! best-dist dist)
                      (when (= best-len max-len) (break)))))
                (set! cur (cast (array-ref prev (bit-and cand 32767)) : i64))
                (set! chain (+ chain 1))))))
        (if (>= best-len 3)
          (let
            [li : i64 (lz-len-code best-len)]
            [di : i64 (lz-dist-code best-dist)]
            [skip : i64 1]
            (set!
              (array-ref tok-sym tok-cnt)
              (cast (+ 256 (- best-len 3)) : u16))
            (set! (array-ref tok-dist tok-cnt) (cast best-dist : u16))
            (set! tok-cnt (+ tok-cnt 1))
            (set!
              (array-ref ll-freq (+ 257 li))
              (+ (array-ref ll-freq (+ 257 li)) 1))
            (set! (array-ref dist-freq di) (+ (array-ref dist-freq di) 1))
            (while (and (< skip best-len) (<= (+ pos skip 3) n))
              (let
                [p2 : i64 (+ pos skip)]
                [h2 : i64 (lz-hash3 src p2)]
                (set! (array-ref prev (bit-and p2 32767)) (array-ref head h2))
                (set! (array-ref head h2) (cast (+ p2 1) : u16)))
              (set! skip (+ skip 1)))
            (set! pos (+ pos best-len)))
          (let
            [lit : i64 (cast (array-ref src pos) : i64)]
            (set! (array-ref tok-sym tok-cnt) (cast lit : u16))
            (set! (array-ref tok-dist tok-cnt) 0)
            (set! tok-cnt (+ tok-cnt 1))
            (set! (array-ref ll-freq lit) (+ (array-ref ll-freq lit) 1))
            (set! pos (+ pos 1))))))
    (set! (array-ref ll-freq 256) 1)
    tok-cnt))

(define (lz-huff-encode
  [orig-len : i64]
  [tok-sym : (& (Slice u16))]
  [tok-dist : (& (Slice u16))]
  [tok-cnt : i64]
  [ll-len : (& (Slice u8))]
  [ll-code : (& (Slice u16))]
  [d-len : (& (Slice u8))]
  [d-code : (& (Slice u16))]
  [comp : (&mut (Slice u8))]) : i64
  (let
    [u-len : u32 (cast orig-len : u32)]
    [out-pos : i64 4]
    [i : i64 0]
    [bitbuf : u64 0]
    [bitcnt : u32 0]
    (set! (array-ref comp 0) (cast (bit-and u-len 255) : u8))
    (set! (array-ref comp 1) (cast (bit-and (shr u-len 8) 255) : u8))
    (set! (array-ref comp 2) (cast (bit-and (shr u-len 16) 255) : u8))
    (set! (array-ref comp 3) (cast (bit-and (shr u-len 24) 255) : u8))
    (while (< i 286)
      (set!
        (array-ref comp out-pos)
        (bit-or (array-ref ll-len i) (shl (array-ref ll-len (+ i 1)) 4)))
      (set! out-pos (+ out-pos 1))
      (set! i (+ i 2)))
    (set! i 0)
    (while (< i 30)
      (set!
        (array-ref comp out-pos)
        (bit-or (array-ref d-len i) (shl (array-ref d-len (+ i 1)) 4)))
      (set! out-pos (+ out-pos 1))
      (set! i (+ i 2)))
    (set! i 0)
    (while (< i tok-cnt)
      (let
        [sym : i64 (cast (array-ref tok-sym i) : i64)]
        (if (< sym 256)
          (begin
            (set!
              bitbuf
              (bit-or
                bitbuf
                (shl (cast (array-ref ll-code sym) : u64) (cast bitcnt : u64))))
            (set! bitcnt (+ bitcnt (cast (array-ref ll-len sym) : u32)))
            (while (>= bitcnt 8)
              (set! (array-ref comp out-pos) (cast (bit-and bitbuf 255) : u8))
              (set! out-pos (+ out-pos 1))
              (set! bitbuf (shr bitbuf 8))
              (set! bitcnt (- bitcnt 8))))
          (let
            [mlen : i64 (+ (- sym 256) 3)]
            [dist : i64 (cast (array-ref tok-dist i) : i64)]
            [li : i64 (lz-len-code mlen)]
            [lsym : i64 (+ 257 li)]
            [leb : u32 (cast (array-ref lz-len-extra li) : u32)]
            [lval : u64
              (cast (- mlen (cast (array-ref lz-len-base li) : i64)) : u64)]
            [di : i64 (lz-dist-code dist)]
            [deb : u32 (cast (array-ref lz-dist-extra di) : u32)]
            [dval : u64
              (cast (- dist (cast (array-ref lz-dist-base di) : i64)) : u64)]
            (set!
              bitbuf
              (bit-or
                bitbuf
                (shl (cast (array-ref ll-code lsym) : u64) (cast bitcnt : u64))))
            (set! bitcnt (+ bitcnt (cast (array-ref ll-len lsym) : u32)))
            (when
              (> leb 0)
              (set! bitbuf (bit-or bitbuf (shl lval (cast bitcnt : u64))))
              (set! bitcnt (+ bitcnt leb)))
            (set!
              bitbuf
              (bit-or
                bitbuf
                (shl (cast (array-ref d-code di) : u64) (cast bitcnt : u64))))
            (set! bitcnt (+ bitcnt (cast (array-ref d-len di) : u32)))
            (when
              (> deb 0)
              (set! bitbuf (bit-or bitbuf (shl dval (cast bitcnt : u64))))
              (set! bitcnt (+ bitcnt deb)))
            (while (>= bitcnt 8)
              (set! (array-ref comp out-pos) (cast (bit-and bitbuf 255) : u8))
              (set! out-pos (+ out-pos 1))
              (set! bitbuf (shr bitbuf 8))
              (set! bitcnt (- bitcnt 8))))))
      (set! i (+ i 1)))
    (set!
      bitbuf
      (bit-or
        bitbuf
        (shl (cast (array-ref ll-code 256) : u64) (cast bitcnt : u64))))
    (set! bitcnt (+ bitcnt (cast (array-ref ll-len 256) : u32)))
    (while (>= bitcnt 8)
      (set! (array-ref comp out-pos) (cast (bit-and bitbuf 255) : u8))
      (set! out-pos (+ out-pos 1))
      (set! bitbuf (shr bitbuf 8))
      (set! bitcnt (- bitcnt 8)))
    (when
      (> bitcnt 0)
      (set! (array-ref comp out-pos) (cast (bit-and bitbuf 255) : u8))
      (set! out-pos (+ out-pos 1)))
    out-pos))

(define (lz-huff-decode
  [comp : (& (Slice u8))]
  [comp-len : i64]
  [ll-table : (&mut (Slice u16))]
  [dist-table : (&mut (Slice u16))]
  [dec : (&mut (Slice u8))]) : i64
  (let
    [orig-len : i64
      (cast
        (bit-or
          (cast (array-ref comp 0) : u32)
          (shl (cast (array-ref comp 1) : u32) 8)
          (shl (cast (array-ref comp 2) : u32) 16)
          (shl (cast (array-ref comp 3) : u32) 24))
        : i64)]
    [ll-len : (Array u8 286) (make-array u8 286)]
    [d-len : (Array u8 30) (make-array u8 30)]
    [tmp-codes : (Array u16 286) (make-array u16 286)]
    [in-pos : i64 4]
    [i : i64 0]
    [bitbuf : u64 0]
    [bitcnt : u32 0]
    [out-pos : i64 0]
    (while (< i 286)
      (let
        [packed : u8 (array-ref comp in-pos)]
        (set! (array-ref ll-len i) (bit-and packed 15))
        (set! (array-ref ll-len (+ i 1)) (shr packed 4))
        (set! in-pos (+ in-pos 1))
        (set! i (+ i 2))))
    (set! i 0)
    (while (< i 30)
      (let
        [packed : u8 (array-ref comp in-pos)]
        (set! (array-ref d-len i) (bit-and packed 15))
        (set! (array-ref d-len (+ i 1)) (shr packed 4))
        (set! in-pos (+ in-pos 1))
        (set! i (+ i 2))))
    (lz-build-canonical (& ll-len) 286 (&mut tmp-codes) ll-table true)
    (lz-build-canonical (& d-len) 30 (&mut tmp-codes) dist-table true)
    (while true
      (while (and (<= bitcnt 48) (< in-pos comp-len))
        (set!
          bitbuf
          (bit-or
            bitbuf
            (shl (cast (array-ref comp in-pos) : u64) (cast bitcnt : u64))))
        (set! in-pos (+ in-pos 1))
        (set! bitcnt (+ bitcnt 8)))
      (let
        [entry : u16 (array-ref ll-table (cast (bit-and bitbuf 4095) : i64))]
        [nb : u32 (cast (bit-and entry 15) : u32)]
        [sym : i64 (cast (shr entry 4) : i64)]
        (when
          (or (= nb 0) (> nb bitcnt))
          (io.panic "invalid litlen huffman code"))
        (set! bitbuf (shr bitbuf (cast nb : u64)))
        (set! bitcnt (- bitcnt nb))
        (cond
          [(< sym 256)
            (when (>= out-pos orig-len) (io.panic "decoded literal overflow"))
            (set! (array-ref dec out-pos) (cast sym : u8))
            (set! out-pos (+ out-pos 1))]
          [(= sym 256) (break)]
          [else
            (let
              [li : i64 (- sym 257)]
              [leb : u32 (cast (array-ref lz-len-extra li) : u32)]
              [lextra : i64 0]
              [mlen : i64 0]
              (when
                (> leb 0)
                (set!
                  lextra
                  (cast
                    (bit-and bitbuf (- (shl (cast 1 : u64) (cast leb : u64)) 1))
                    : i64))
                (set! bitbuf (shr bitbuf (cast leb : u64)))
                (set! bitcnt (- bitcnt leb)))
              (set! mlen (+ (cast (array-ref lz-len-base li) : i64) lextra))
              (let
                [dentry : u16
                  (array-ref dist-table (cast (bit-and bitbuf 4095) : i64))]
                [dnb : u32 (cast (bit-and dentry 15) : u32)]
                [di : i64 (cast (shr dentry 4) : i64)]
                (when
                  (or (= dnb 0) (> dnb bitcnt))
                  (io.panic "invalid dist huffman code"))
                (set! bitbuf (shr bitbuf (cast dnb : u64)))
                (set! bitcnt (- bitcnt dnb))
                (let
                  [deb : u32 (cast (array-ref lz-dist-extra di) : u32)]
                  [dextra : i64 0]
                  [dist : i64 0]
                  (when
                    (> deb 0)
                    (set!
                      dextra
                      (cast
                        (bit-and
                          bitbuf
                          (- (shl (cast 1 : u64) (cast deb : u64)) 1))
                        : i64))
                    (set! bitbuf (shr bitbuf (cast deb : u64)))
                    (set! bitcnt (- bitcnt deb)))
                  (set!
                    dist
                    (+ (cast (array-ref lz-dist-base di) : i64) dextra))
                  (when
                    (or
                      (<= dist 0)
                      (> dist out-pos)
                      (> (+ out-pos mlen) orig-len))
                    (io.panic "invalid lz77 backreference"))
                  (let
                    [src-pos : i64 (- out-pos dist)]
                    [k : i64 0]
                    (while (< k mlen)
                      (set!
                        (array-ref dec (+ out-pos k))
                        (array-ref dec (+ src-pos k)))
                      (set! k (+ k 1)))
                    (set! out-pos (+ out-pos mlen))))))])))
    out-pos))

(define (lz-push-str-bounded
  [dst : (&mut (Slice u8))]
  [pos : i64]
  [n : i64]
  [s : (& str)]) : i64
  (let
    [slen : i64 (string.string-length s)]
    [i : i64 0]
    [p : i64 pos]
    (while (and (< i slen) (< p n))
      (set! (array-ref dst p) (cast (string.string-ref s i) : u8))
      (set! p (+ p 1))
      (set! i (+ i 1)))
    p))

(define (lz-fill-corpus [dst : (&mut (Slice u8))] [n : i64]) : unit
  (let
    [routes : (Array String 4)
      (array
        "/api/v2/metrics/ingest "
        "/api/v2/traces/query "
        "/api/v2/logs/compact "
        "/api/v2/health/status ")]
    [state : u64 0x6a09e667f3bcc908]
    [pos : i64 0]
    [rec : i64 0]
    (while (< pos n)
      (set! state (+ (* state 6364136223846793005) 1442695040888963407))
      (let
        [r : u64 (shr state 32)]
        [ri : i64 (cast (bit-and r 3) : i64)]
        [per : i64 (+ 1 (bit-and rec 3))]
        [rlen : i64 (+ 10 (cast (bit-and (shr r 4) 15) : i64))]
        [base : i64 (+ 65 (cast (bit-and (shr r 8) 31) : i64))]
        (set! pos (lz-push-str-bounded dst pos n "REC host=worker-0"))
        (when
          (< pos n)
          (set! (array-ref dst pos) (cast (+ 48 (bit-and rec 7)) : u8))
          (set! pos (+ pos 1)))
        (set! pos (lz-push-str-bounded dst pos n " path="))
        (set! pos (lz-push-str-bounded dst pos n (array-ref routes ri)))
        (set! pos (lz-push-str-bounded dst pos n "run="))
        (let
          [k : i64 0]
          (while (and (< k rlen) (< pos n))
            (set! (array-ref dst pos) (cast (+ base (% k per)) : u8))
            (set! pos (+ pos 1))
            (set! k (+ k 1))))
        (set! pos (lz-push-str-bounded dst pos n " bin="))
        (let
          [k : i64 0]
          (while (and (< k 16) (< pos n))
            (set! state (+ (* state 6364136223846793005) 1442695040888963407))
            (set! (array-ref dst pos) (cast (bit-and (shr state 48) 255) : u8))
            (set! pos (+ pos 1))
            (set! k (+ k 1))))
        (when (< pos n) (set! (array-ref dst pos) 10) (set! pos (+ pos 1))))
      (set! rec (+ rec 1)))))

(define (lz-zero-u8 [n : i64]) : u8vec.Vec
  (let
    [v : u8vec.Vec (u8vec.with-capacity n)]
    [i : i64 0]
    (while (< i n)
      (u8vec.push! v 0)
      (set! i (+ i 1)))
    v))

(define (lz-zero-u16 [n : i64]) : u16vec.Vec
  (let
    [v : u16vec.Vec (u16vec.with-capacity n)]
    [i : i64 0]
    (while (< i n)
      (u16vec.push! v 0)
      (set! i (+ i 1)))
    v))

(define (lz-bench [n : i64] [rounds : i64]) : u64
  (let
    [src : u8vec.Vec (lz-zero-u8 n)]
    [comp : u8vec.Vec (lz-zero-u8 (+ n (/ n 2) 512))]
    [dec : u8vec.Vec (lz-zero-u8 n)]
    [head : u16vec.Vec (lz-zero-u16 4096)]
    [prev : u16vec.Vec (lz-zero-u16 32768)]
    [tok-sym : u16vec.Vec (lz-zero-u16 n)]
    [tok-dist : u16vec.Vec (lz-zero-u16 n)]
    [ll-table : u16vec.Vec (lz-zero-u16 4096)]
    [dist-table : u16vec.Vec (lz-zero-u16 4096)]
    [ll-freq : (Array u32 286) (make-array u32 286)]
    [dist-freq : (Array u32 30) (make-array u32 30)]
    [ll-len : (Array u8 286) (make-array u8 286)]
    [d-len : (Array u8 30) (make-array u8 30)]
    [ll-code : (Array u16 286) (make-array u16 286)]
    [d-code : (Array u16 30) (make-array u16 30)]
    [acc : u64 lz-hash-basis]
    [round : i64 0]
    (lz-fill-corpus (u8vec.view-mut (&mut src)) n)
    (while (< round rounds)
      (let
        [sv : (&mut src (Slice u8)) (u8vec.view-mut (&mut src))]
        [p : i64 (bit-and (* round 19) 255)]
        (while (< p n)
          (set!
            (array-ref sv p)
            (cast
              (bit-xor (cast (array-ref sv p) : i64) (bit-and (+ round p) 15))
              : u8))
          (set! p (+ p 256))))
      (let
        [tok-cnt : i64
          (lz-lz77-encode
            (u8vec.view (& src))
            n
            (u16vec.view-mut (&mut head))
            (u16vec.view-mut (&mut prev))
            (u16vec.view-mut (&mut tok-sym))
            (u16vec.view-mut (&mut tok-dist))
            (&mut ll-freq)
            (&mut dist-freq))]
        [comp-len : i64 0]
        [dec-len : i64 0]
        (lz-build-lengths (& ll-freq) 286 (&mut ll-len))
        (lz-build-lengths (& dist-freq) 30 (&mut d-len))
        (lz-build-canonical
          (& ll-len)
          286
          (&mut ll-code)
          (u16vec.view-mut (&mut ll-table))
          false)
        (lz-build-canonical
          (& d-len)
          30
          (&mut d-code)
          (u16vec.view-mut (&mut dist-table))
          false)
        (set!
          comp-len
          (lz-huff-encode
            n
            (u16vec.view (& tok-sym))
            (u16vec.view (& tok-dist))
            tok-cnt
            (& ll-len)
            (& ll-code)
            (& d-len)
            (& d-code)
            (u8vec.view-mut (&mut comp))))
        (when
          (>= (* comp-len 100) (* n 65))
          (io.panic "compression ratio below threshold"))
        (set!
          dec-len
          (lz-huff-decode
            (u8vec.view (& comp))
            comp-len
            (u16vec.view-mut (&mut ll-table))
            (u16vec.view-mut (&mut dist-table))
            (u8vec.view-mut (&mut dec))))
        (when (!= dec-len n) (io.panic "decoded length mismatch"))
        (set! acc (lz-mix acc (cast comp-len : u64)))
        (let
          [cv : (& comp (Slice u8)) (u8vec.view (& comp))]
          [sv : (& src (Slice u8)) (u8vec.view (& src))]
          [dv : (& dec (Slice u8)) (u8vec.view (& dec))]
          [i : i64 0]
          (while (< i comp-len)
            (set! acc (lz-mix acc (cast (array-ref cv i) : u64)))
            (set! i (+ i 1)))
          (set! i 0)
          (while (< i n)
            (let
              [b : u8 (array-ref dv i)]
              (when
                (!= b (array-ref sv i))
                (io.panic "lz77 huffman roundtrip mismatch"))
              (set! acc (lz-mix acc (cast b : u64))))
            (set! i (+ i 1)))))
      (set! round (+ round 1)))
    acc))

(define (main) : i64
  (let
    [n : i64 (string.>int (io.arg 1))]
    [rounds : i64 (string.>int (io.arg 2))]
    (io.println "{}" (lz-bench n rounds))
    0))