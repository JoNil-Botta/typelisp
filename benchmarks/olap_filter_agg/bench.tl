;# benchmarks/olap_filter_agg/bench.tl - Columnar SoA filter + hash group-by.
;#
;# Equivalent to benchmarks/olap_filter_agg/baseline.c. Allocates a 100K-row
;# Structure-of-Arrays (SoA) table with `u32` (group key), `i32` (timestamp),
;# `i64` (quantity), `u8` (status flags), and `f64` (unit price) columns plus
;# batched selection vectors and an open-addressing hash aggregation table.
;# Each round executes a two-stage multi-predicate filter into selection
;# vectors, aggregates matching rows by group key (`count`, `sum`, `min`, `max`
;# over both `i64` quantities and `f64` revenue/prices), checks conservation
;# and min/max/sum invariants, folds all occupied buckets into a wrapping
;# 64-bit FNV-1a checksum, and feeds the checksum back into strided row updates
;# and the next round's predicate window.
(import stdlib.io)
(import stdlib.math)
(import stdlib.string)
(import stdlib.vector)
(import (vector.vector f64 core) as f64vec)
(import (vector.vector i32 core) as i32vec)
(import (vector.vector i64 core) as i64vec)
(import (vector.vector u32 core) as u32vec)
(import (vector.vector u8 core) as u8vec)

(define olap-hash-basis : u64
  0xcbf29ce484222325)
(define olap-hash-prime : u64
  1099511628211)
(define olap-batch-size : i64
  4096)
(define olap-ht-cap : i64
  2048)
(define olap-ht-mask : u32
  2047)
(define olap-num-groups : i64
  1152)
(define olap-key-mul : u32
  0x9e3779b1)
(define olap-key-xor : u32
  0x5a5a1234)
(define olap-hash-mul : u32
  0x45d9f3b)

(define (olap-mix [h : u64] [v : u64]) : u64
  (* (bit-xor h v) olap-hash-prime))

(define (olap-min-i64 [a : i64] [b : i64]) : i64
  (if (< a b)
    a
    b))

(define (olap-key-from-gid [gid : u64]) : u32
  (let
    [g : u32 (cast gid : u32)]
    (bit-xor (* g olap-key-mul) olap-key-xor)))

(define (olap-hash-key [key : u32]) : i64
  (let
    [x : u32 key]
    (set! x (* (bit-xor x (shr x 16)) olap-hash-mul))
    (set! x (* (bit-xor x (shr x 16)) olap-hash-mul))
    (set! x (bit-xor x (shr x 16)))
    (cast (bit-and x olap-ht-mask) : i64)))

(define (olap-zero-u32-vec [n : i64]) : u32vec.Vec
  (let
    [v : u32vec.Vec (u32vec.with-capacity n)]
    [i : i64 0]
    (while (< i n)
      (u32vec.push! v 0)
      (set! i (+ i 1)))
    v))

(define (olap-zero-i32-vec [n : i64]) : i32vec.Vec
  (let
    [v : i32vec.Vec (i32vec.with-capacity n)]
    [i : i64 0]
    (while (< i n)
      (i32vec.push! v 0)
      (set! i (+ i 1)))
    v))

(define (olap-zero-i64-vec [n : i64]) : i64vec.Vec
  (let
    [v : i64vec.Vec (i64vec.with-capacity n)]
    [i : i64 0]
    (while (< i n)
      (i64vec.push! v 0)
      (set! i (+ i 1)))
    v))

(define (olap-zero-u8-vec [n : i64]) : u8vec.Vec
  (let
    [v : u8vec.Vec (u8vec.with-capacity n)]
    [i : i64 0]
    (while (< i n)
      (u8vec.push! v 0)
      (set! i (+ i 1)))
    v))

(define (olap-zero-f64-vec [n : i64]) : f64vec.Vec
  (let
    [v : f64vec.Vec (f64vec.with-capacity n)]
    [i : i64 0]
    (while (< i n)
      (f64vec.push! v 0.0)
      (set! i (+ i 1)))
    v))

(define (olap-gid-from-rand [r : u64]) : u64
  (if (< (bit-and r 7) 5)
    (bit-and (shr r 3) 127)
    (+ 128 (% (shr r 3) 1024))))

(define (olap-flag-from-rand [r : u64]) : u8
  (let
    [lo : u64 (bit-and (shr r 32) 127)]
    [del : u64
      (if (= (bit-and (shr r 39) 7) 0)
        128
        0)]
    (cast (bit-or lo del) : u8)))

(define (olap-init
  [col-key : (&mut col-key (Slice u32))]
  [col-ts : (&mut col-ts (Slice i32))]
  [col-qty : (&mut col-qty (Slice i64))]
  [col-flag : (&mut col-flag (Slice u8))]
  [col-price : (&mut col-price (Slice f64))]
  [nrows : i64]) : unit
  (let
    [state : u64 0x243f6a8885a308d3]
    [i : i64 0]
    (while (< i nrows)
      (set! state (+ (* state 6364136223846793005) 1442695040888963407))
      (let
        [r0 : u64 (shr state 16)]
        (set! state (+ (* state 6364136223846793005) 1442695040888963407))
        (let
          [r1 : u64 (shr state 16)]
          [gid : u64 (olap-gid-from-rand r0)]
          [ts-val : i64 (- (cast (% (shr r0 14) 100001) : i64) 10000)]
          [qty-val : i64 (- (cast (% r1 241) : i64) 40)]
          [price-cents : i64 (+ 100 (cast (% (shr r1 10) 25000) : i64))]
          (set! (array-ref col-key i) (olap-key-from-gid gid))
          (set! (array-ref col-ts i) (cast ts-val : i32))
          (set! (array-ref col-qty i) qty-val)
          (set! (array-ref col-flag i) (olap-flag-from-rand r0))
          (set! (array-ref col-price i) (* (cast price-cents : f64) 0.01))))
      (set! i (+ i 1)))))

(define (olap-filter-stage1
  [col-flag : (& col-flag (Slice u8))]
  [col-ts : (& col-ts (Slice i32))]
  [base : i64]
  [end : i64]
  [ts-lo : i32]
  [ts-hi : i32]
  [sel-a : (&mut sel-a (Slice u32))]) : i64
  (let
    [out-len : i64 0]
    [i : i64 base]
    (while (< i end)
      (let
        [f : u8 (array-ref col-flag i)]
        (when
          (and (!= (bit-and f 3) 0) (= (bit-and f 128) 0))
          (let
            [t : i32 (array-ref col-ts i)]
            (when
              (and (>= t ts-lo) (<= t ts-hi))
              (set! (array-ref sel-a out-len) (cast i : u32))
              (set! out-len (+ out-len 1))))))
      (set! i (+ i 1)))
    out-len))

(define (olap-filter-stage2
  [col-qty : (& col-qty (Slice i64))]
  [col-price : (& col-price (Slice f64))]
  [col-key : (& col-key (Slice u32))]
  [sel-a : (& sel-a (Slice u32))]
  [n-a : i64]
  [qty-lo : i64]
  [qty-hi : i64]
  [price-lo : f64]
  [price-hi : f64]
  [key-exclude : u32]
  [sel-b : (&mut sel-b (Slice u32))]) : i64
  (let
    [out-len : i64 0]
    [k : i64 0]
    (while (< k n-a)
      (let
        [row : i64 (cast (array-ref sel-a k) : i64)]
        [q : i64 (array-ref col-qty row)]
        (when
          (and (>= q qty-lo) (<= q qty-hi))
          (let
            [p : f64 (array-ref col-price row)]
            (when
              (and (>= p price-lo) (<= p price-hi))
              (let
                [gk : u32 (array-ref col-key row)]
                (when
                  (!= (bit-and gk 7) key-exclude)
                  (set! (array-ref sel-b out-len) (cast row : u32))
                  (set! out-len (+ out-len 1))))))))
      (set! k (+ k 1)))
    out-len))

(define (olap-hash-groupby
  [col-key : (& col-key (Slice u32))]
  [col-qty : (& col-qty (Slice i64))]
  [col-price : (& col-price (Slice f64))]
  [sel : (& sel (Slice u32))]
  [sel-len : i64]
  [ht-used : (&mut ht-used (Slice u8))]
  [ht-key : (&mut ht-key (Slice u32))]
  [ht-count : (&mut ht-count (Slice i64))]
  [ht-sum-qty : (&mut ht-sum-qty (Slice i64))]
  [ht-min-qty : (&mut ht-min-qty (Slice i64))]
  [ht-max-qty : (&mut ht-max-qty (Slice i64))]
  [ht-sum-rev : (&mut ht-sum-rev (Slice f64))]
  [ht-min-price : (&mut ht-min-price (Slice f64))]
  [ht-max-price : (&mut ht-max-price (Slice f64))]) : i64
  (let
    [batch-qty : i64 0]
    [k : i64 0]
    (while (< k sel-len)
      (let
        [row : i64 (cast (array-ref sel k) : i64)]
        [gk : u32 (array-ref col-key row)]
        [q : i64 (array-ref col-qty row)]
        [p : f64 (array-ref col-price row)]
        [rev : f64 (* (cast q : f64) p)]
        [slot : i64 (olap-hash-key gk)]
        [probes : i64 0]
        (set! batch-qty (+ batch-qty q))
        (while (< probes olap-ht-cap)
          (if (= (array-ref ht-used slot) 0)
            (begin
              (set! (array-ref ht-used slot) 1)
              (set! (array-ref ht-key slot) gk)
              (set! (array-ref ht-count slot) 1)
              (set! (array-ref ht-sum-qty slot) q)
              (set! (array-ref ht-min-qty slot) q)
              (set! (array-ref ht-max-qty slot) q)
              (set! (array-ref ht-sum-rev slot) rev)
              (set! (array-ref ht-min-price slot) p)
              (set! (array-ref ht-max-price slot) p)
              (break))
            (if (= (array-ref ht-key slot) gk)
              (begin
                (set! (array-ref ht-count slot) (+ (array-ref ht-count slot) 1))
                (set!
                  (array-ref ht-sum-qty slot)
                  (+ (array-ref ht-sum-qty slot) q))
                (when
                  (< q (array-ref ht-min-qty slot))
                  (set! (array-ref ht-min-qty slot) q))
                (when
                  (> q (array-ref ht-max-qty slot))
                  (set! (array-ref ht-max-qty slot) q))
                (set!
                  (array-ref ht-sum-rev slot)
                  (+ (array-ref ht-sum-rev slot) rev))
                (when
                  (< p (array-ref ht-min-price slot))
                  (set! (array-ref ht-min-price slot) p))
                (when
                  (> p (array-ref ht-max-price slot))
                  (set! (array-ref ht-max-price slot) p))
                (break))
              (begin
                (set! slot (bit-and (+ slot 1) 2047))
                (set! probes (+ probes 1))))))
        (when
          (>= probes olap-ht-cap)
          (io.panic "olap_filter_agg: hash table full")))
      (set! k (+ k 1)))
    batch-qty))

(define (olap-verify-and-hash
  [ht-used : (& ht-used (Slice u8))]
  [ht-key : (& ht-key (Slice u32))]
  [ht-count : (& ht-count (Slice i64))]
  [ht-sum-qty : (& ht-sum-qty (Slice i64))]
  [ht-min-qty : (& ht-min-qty (Slice i64))]
  [ht-max-qty : (& ht-max-qty (Slice i64))]
  [ht-sum-rev : (& ht-sum-rev (Slice f64))]
  [ht-min-price : (& ht-min-price (Slice f64))]
  [ht-max-price : (& ht-max-price (Slice f64))]
  [nrows : i64]
  [total-selected : i64]
  [total-qty : i64]
  [acc : u64]) : u64
  (let
    [h : u64 acc]
    [groups : i64 0]
    [sum-counts : i64 0]
    [sum-qtys : i64 0]
    [s : i64 0]
    (while (< s olap-ht-cap)
      (when
        (!= (array-ref ht-used s) 0)
        (let
          [gk : u32 (array-ref ht-key s)]
          [cnt : i64 (array-ref ht-count s)]
          [sq : i64 (array-ref ht-sum-qty s)]
          [minq : i64 (array-ref ht-min-qty s)]
          [maxq : i64 (array-ref ht-max-qty s)]
          [sr : f64 (array-ref ht-sum-rev s)]
          [minp : f64 (array-ref ht-min-price s)]
          [maxp : f64 (array-ref ht-max-price s)]
          [rev-lo : f64 (- (* (cast sq : f64) minp) 1.0e-5)]
          [rev-hi : f64 (+ (* (cast sq : f64) maxp) 1.0e-5)]
          (when
            (or
              (<= cnt 0)
              (> minq maxq)
              (< sq (* minq cnt))
              (> sq (* maxq cnt)))
            (io.panic "olap_filter_agg: integer group invariant failed"))
          (when
            (or (not (<= minp maxp)) (not (>= sr rev-lo)) (not (<= sr rev-hi)))
            (io.panic "olap_filter_agg: float group invariant failed"))
          (set! groups (+ groups 1))
          (set! sum-counts (+ sum-counts cnt))
          (set! sum-qtys (+ sum-qtys sq))
          (set! h (olap-mix h (cast s : u64)))
          (set! h (olap-mix h (cast gk : u64)))
          (set! h (olap-mix h (cast cnt : u64)))
          (set! h (olap-mix h (cast sq : u64)))
          (set! h (olap-mix h (cast minq : u64)))
          (set! h (olap-mix h (cast maxq : u64)))
          (set! h (olap-mix h (math.f64-to-bits sr)))
          (set! h (olap-mix h (math.f64-to-bits minp)))
          (set! h (olap-mix h (math.f64-to-bits maxp)))))
      (set! s (+ s 1)))
    (when
      (or
        (<= total-selected 0)
        (>= total-selected nrows)
        (<= groups 0)
        (> groups olap-num-groups)
        (!= sum-counts total-selected)
        (!= sum-qtys total-qty))
      (io.panic "olap_filter_agg: round conservation invariant failed"))
    (set! h (olap-mix h (cast total-selected : u64)))
    (set! h (olap-mix h (cast groups : u64)))
    h))

(define (olap-feedback
  [col-key : (&mut col-key (Slice u32))]
  [col-ts : (&mut col-ts (Slice i32))]
  [col-qty : (&mut col-qty (Slice i64))]
  [col-flag : (&mut col-flag (Slice u8))]
  [col-price : (&mut col-price (Slice f64))]
  [nrows : i64]
  [acc : u64]) : unit
  (let
    [i : i64 (cast (bit-and acc 15) : i64)]
    (while (< i nrows)
      (let
        [h0 : u64 (olap-mix acc (cast i : u64))]
        [h1 : u64 (olap-mix h0 0x9e3779b97f4a7c15)]
        [r0 : u64 (shr h0 16)]
        [r1 : u64 (shr h1 16)]
        [gid : u64 (olap-gid-from-rand r0)]
        [ts-val : i64 (- (cast (% (shr r0 14) 100001) : i64) 10000)]
        [qty-val : i64 (- (cast (% r1 241) : i64) 40)]
        [price-cents : i64 (+ 100 (cast (% (shr r1 10) 25000) : i64))]
        (set! (array-ref col-key i) (olap-key-from-gid gid))
        (set! (array-ref col-ts i) (cast ts-val : i32))
        (set! (array-ref col-qty i) qty-val)
        (set! (array-ref col-flag i) (olap-flag-from-rand r0))
        (set! (array-ref col-price i) (* (cast price-cents : f64) 0.01)))
      (set! i (+ i 16)))))

(define (olap-clear-ht [ht-used : (&mut ht-used (Slice u8))]) : unit
  (let
    [s : i64 0]
    (while (< s olap-ht-cap)
      (set! (array-ref ht-used s) 0)
      (set! s (+ s 1)))))

(define (olap-bench [nrows : i64] [rounds : i64]) : u64
  (let
    [col-key : u32vec.Vec (olap-zero-u32-vec nrows)]
    [col-ts : i32vec.Vec (olap-zero-i32-vec nrows)]
    [col-qty : i64vec.Vec (olap-zero-i64-vec nrows)]
    [col-flag : u8vec.Vec (olap-zero-u8-vec nrows)]
    [col-price : f64vec.Vec (olap-zero-f64-vec nrows)]
    [sel-a : u32vec.Vec (olap-zero-u32-vec olap-batch-size)]
    [sel-b : u32vec.Vec (olap-zero-u32-vec olap-batch-size)]
    [ht-used : u8vec.Vec (olap-zero-u8-vec olap-ht-cap)]
    [ht-key : u32vec.Vec (olap-zero-u32-vec olap-ht-cap)]
    [ht-count : i64vec.Vec (olap-zero-i64-vec olap-ht-cap)]
    [ht-sum-qty : i64vec.Vec (olap-zero-i64-vec olap-ht-cap)]
    [ht-min-qty : i64vec.Vec (olap-zero-i64-vec olap-ht-cap)]
    [ht-max-qty : i64vec.Vec (olap-zero-i64-vec olap-ht-cap)]
    [ht-sum-rev : f64vec.Vec (olap-zero-f64-vec olap-ht-cap)]
    [ht-min-price : f64vec.Vec (olap-zero-f64-vec olap-ht-cap)]
    [ht-max-price : f64vec.Vec (olap-zero-f64-vec olap-ht-cap)]
    [acc : u64 olap-hash-basis]
    [round : i64 0]
    (olap-init
      (u32vec.view-mut (&mut col-key))
      (i32vec.view-mut (&mut col-ts))
      (i64vec.view-mut (&mut col-qty))
      (u8vec.view-mut (&mut col-flag))
      (f64vec.view-mut (&mut col-price))
      nrows)
    (while (< round rounds)
      (let
        [ru : u64 (cast round : u64)]
        [shift : i64 (cast (% (+ (* ru 1319) (bit-and acc 1023)) 18000) : i64)]
        [ts-lo : i32 (cast (+ -2000 shift) : i32)]
        [ts-hi : i32 (cast (+ (+ -2000 shift) 75000) : i32)]
        [qty-lo : i64 (+ 1 (cast (% ru 9) : i64))]
        [qty-hi : i64 (+ 185 (cast (% (+ (shr acc 10) ru) 16) : i64))]
        [price-lo : f64 (cast (+ 10 (cast (% ru 20) : i64)) : f64)]
        [price-hi : f64
          (cast (+ 225 (cast (% (+ (shr acc 16) ru) 21) : i64)) : f64)]
        [key-exclude : u32 (cast (bit-and (+ ru (shr acc 24)) 7) : u32)]
        [total-selected : i64 0]
        [total-qty : i64 0]
        [base : i64 0]
        (olap-clear-ht (u8vec.view-mut (&mut ht-used)))
        (while (< base nrows)
          (let
            [end : i64 (olap-min-i64 (+ base olap-batch-size) nrows)]
            [n-a : i64
              (olap-filter-stage1
                (u8vec.view (& col-flag))
                (i32vec.view (& col-ts))
                base
                end
                ts-lo
                ts-hi
                (u32vec.view-mut (&mut sel-a)))]
            [n-b : i64
              (olap-filter-stage2
                (i64vec.view (& col-qty))
                (f64vec.view (& col-price))
                (u32vec.view (& col-key))
                (u32vec.view (& sel-a))
                n-a
                qty-lo
                qty-hi
                price-lo
                price-hi
                key-exclude
                (u32vec.view-mut (&mut sel-b)))]
            [batch-qty : i64
              (olap-hash-groupby
                (u32vec.view (& col-key))
                (i64vec.view (& col-qty))
                (f64vec.view (& col-price))
                (u32vec.view (& sel-b))
                n-b
                (u8vec.view-mut (&mut ht-used))
                (u32vec.view-mut (&mut ht-key))
                (i64vec.view-mut (&mut ht-count))
                (i64vec.view-mut (&mut ht-sum-qty))
                (i64vec.view-mut (&mut ht-min-qty))
                (i64vec.view-mut (&mut ht-max-qty))
                (f64vec.view-mut (&mut ht-sum-rev))
                (f64vec.view-mut (&mut ht-min-price))
                (f64vec.view-mut (&mut ht-max-price)))]
            (set! total-selected (+ total-selected n-b))
            (set! total-qty (+ total-qty batch-qty)))
          (set! base (+ base olap-batch-size)))
        (set!
          acc
          (olap-verify-and-hash
            (u8vec.view (& ht-used))
            (u32vec.view (& ht-key))
            (i64vec.view (& ht-count))
            (i64vec.view (& ht-sum-qty))
            (i64vec.view (& ht-min-qty))
            (i64vec.view (& ht-max-qty))
            (f64vec.view (& ht-sum-rev))
            (f64vec.view (& ht-min-price))
            (f64vec.view (& ht-max-price))
            nrows
            total-selected
            total-qty
            acc))
        (olap-feedback
          (u32vec.view-mut (&mut col-key))
          (i32vec.view-mut (&mut col-ts))
          (i64vec.view-mut (&mut col-qty))
          (u8vec.view-mut (&mut col-flag))
          (f64vec.view-mut (&mut col-price))
          nrows
          acc))
      (set! round (+ round 1)))
    acc))

(define (main) : i64
  (let
    [nrows : i64 (string.>int (io.arg 1))]
    [rounds : i64 (string.>int (io.arg 2))]
    (io.println "{}" (olap-bench nrows rounds))
    0))