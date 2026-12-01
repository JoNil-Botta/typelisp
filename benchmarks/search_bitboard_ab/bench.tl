;# benchmarks/search_bitboard_ab/bench.tl - 64-bit bitboard Othello alpha-beta + Zobrist TT.
;#
;# Equivalent to benchmarks/search_bitboard_ab/baseline.c. Runs fixed-depth
;# negamax alpha-beta search with a power-of-2 Zobrist transposition table
;# (exact/lower/upper bounds + TT best-move ordering) on 64-bit bitboard 8x8
;# Othello midgame positions across deterministic test positions and rounds.
;# Uses fixed (Array u8 64) per-ply move stacks and portable u64 SWAR popcount +
;# LSB/De Bruijn tzcnt bit-scanning helpers, verifies bitboard/legal-move/
;# Zobrist/bound/TT invariants, and prints a wrapping 64-bit FNV-1a checksum.
(import stdlib.io)
(import stdlib.string)
(import stdlib.vector)

(defstruct TTEntry
  (key u64)
  (score i32)
  (depth i16)
  (flag u8)
  (best-move u8))

(defstruct Position
  (my u64)
  (opp u64)
  (hash u64)
  (side i32)
  (ply i32))

(defstruct SearchStats
  (nodes u64)
  (tt-probes u64)
  (tt-hits u64)
  (tt-cutoffs u64)
  (beta-cutoffs u64)
  (pass-nodes u64))

(defstruct RootResult
  (score i32)
  (best-move i32))

(import (vector.vector TTEntry core) as ttvec)
(import (vector.vector Position core) as posvec)
(import (vector.vector u64 core) as u64vec)

(define ab-hash-basis : u64
  0xcbf29ce484222325)
(define ab-hash-prime : u64
  1099511628211)
(define ab-debruijn-mul : u64
  0x03f79d71b4cb0a89)
(define ab-tt-size : i64
  32768)
(define ab-tt-mask : u64
  32767)
(define ab-tt-none : u8
  (cast 0 : u8))
(define ab-tt-exact : u8
  (cast 1 : u8))
(define ab-tt-lower : u8
  (cast 2 : u8))
(define ab-tt-upper : u8
  (cast 3 : u8))
(define ab-move-pass : u8
  (cast 64 : u8))
(define ab-move-none : u8
  (cast 255 : u8))
(define ab-score-inf : i32
  (cast 200000 : i32))
(define ab-score-max : i32
  (cast 110000 : i32))
(define ab-score-win : i64
  100000)
(define ab-not-a : u64
  0xfefefefefefefefe)
(define ab-not-h : u64
  0x7f7f7f7f7f7f7f7f)
(define ab-inner-h : u64
  0x7e7e7e7e7e7e7e7e)
(define ab-inner-v : u64
  0x00ffffffffffff00)
(define ab-inner-d : u64
  0x007e7e7e7e7e7e00)
(define ab-mask-corner : u64
  0x8100000000000081)
(define ab-mask-xsq : u64
  0x0042000000004200)
(define ab-mask-csq : u64
  0x4281000000008142)
(define ab-mask-outer-edge : u64
  0x2400810000810024)
(define ab-mask-center-edge : u64
  0x1800008181000018)
(define ab-mask-inner-center : u64
  0x0000001818000000)
(define ab-mask-inner-ring : u64
  0x00003c24243c0000)
(define ab-mask-buffer-ring : u64
  0x003c424242423c00)
(define ab-debruijn-table : (Array u8 64)
  (array
    0
    1
    48
    2
    57
    49
    28
    3
    61
    58
    50
    42
    38
    29
    17
    4
    62
    55
    59
    36
    53
    51
    43
    22
    45
    39
    33
    30
    24
    18
    12
    5
    63
    47
    56
    27
    60
    41
    37
    16
    54
    35
    52
    21
    44
    32
    23
    11
    46
    26
    40
    15
    34
    20
    31
    10
    25
    14
    19
    9
    13
    8
    7
    6))
(define ab-sq-order : (Array u8 64)
  (array
    220
    50
    160
    130
    130
    160
    50
    220
    50
    20
    90
    100
    100
    90
    20
    50
    160
    90
    140
    115
    115
    140
    90
    160
    130
    100
    115
    120
    120
    115
    100
    130
    130
    100
    115
    120
    120
    115
    100
    130
    160
    90
    140
    115
    115
    140
    90
    160
    50
    20
    90
    100
    100
    90
    20
    50
    220
    50
    160
    130
    130
    160
    50
    220))
(define ab-dir-dr : (Array i64 8)
  (array -1 -1 -1 0 0 1 1 1))
(define ab-dir-dc : (Array i64 8)
  (array -1 0 1 -1 1 -1 0 1))

(define (ab-mix [h : u64] [v : u64]) : u64
  (* (bit-xor h v) ab-hash-prime))

(define (ab-splitmix [x : u64]) : u64
  (let
    [z : u64 (+ x 0x9e3779b97f4a7c15)]
    (set! z (* (bit-xor z (shr z 30)) 0xbf58476d1ce4e5b9))
    (set! z (* (bit-xor z (shr z 27)) 0x94d049bb133111eb))
    (bit-xor z (shr z 31))))

(define (ab-popcount [x : u64]) : i64
  (let
    [a : u64 (- x (bit-and (shr x 1) 0x5555555555555555))]
    [b : u64
      (+ (bit-and a 0x3333333333333333) (bit-and (shr a 2) 0x3333333333333333))]
    [c : u64 (bit-and (+ b (shr b 4)) 0x0f0f0f0f0f0f0f0f)]
    (cast (shr (* c 0x0101010101010101) 56) : i64)))

(define (ab-tzcnt-lsb [lsb : u64]) : i64
  (let
    [idx : i64 (cast (shr (* lsb ab-debruijn-mul) 58) : i64)]
    (cast (array-ref ab-debruijn-table idx) : i64)))

(define (ab-gen-moves [my : u64] [opp : u64]) : u64
  (let
    [empty : u64 (bit-not (bit-or my opp))]
    [mh : u64 (bit-and opp ab-inner-h)]
    [mv : u64 (bit-and opp ab-inner-v)]
    [md : u64 (bit-and opp ab-inner-d)]
    [moves : u64 0]
    [t : u64 (bit-and (shl my 1) mh)]
    ; East (+1)
    (set! t (bit-or t (bit-and (shl t 1) mh)))
    (set! t (bit-or t (bit-and (shl t 1) mh)))
    (set! t (bit-or t (bit-and (shl t 1) mh)))
    (set! t (bit-or t (bit-and (shl t 1) mh)))
    (set! t (bit-or t (bit-and (shl t 1) mh)))
    (set! moves (bit-or moves (bit-and (shl t 1) empty)))
    ; West (-1)
    (set! t (bit-and (shr my 1) mh))
    (set! t (bit-or t (bit-and (shr t 1) mh)))
    (set! t (bit-or t (bit-and (shr t 1) mh)))
    (set! t (bit-or t (bit-and (shr t 1) mh)))
    (set! t (bit-or t (bit-and (shr t 1) mh)))
    (set! t (bit-or t (bit-and (shr t 1) mh)))
    (set! moves (bit-or moves (bit-and (shr t 1) empty)))
    ; South (+8)
    (set! t (bit-and (shl my 8) mv))
    (set! t (bit-or t (bit-and (shl t 8) mv)))
    (set! t (bit-or t (bit-and (shl t 8) mv)))
    (set! t (bit-or t (bit-and (shl t 8) mv)))
    (set! t (bit-or t (bit-and (shl t 8) mv)))
    (set! t (bit-or t (bit-and (shl t 8) mv)))
    (set! moves (bit-or moves (bit-and (shl t 8) empty)))
    ; North (-8)
    (set! t (bit-and (shr my 8) mv))
    (set! t (bit-or t (bit-and (shr t 8) mv)))
    (set! t (bit-or t (bit-and (shr t 8) mv)))
    (set! t (bit-or t (bit-and (shr t 8) mv)))
    (set! t (bit-or t (bit-and (shr t 8) mv)))
    (set! t (bit-or t (bit-and (shr t 8) mv)))
    (set! moves (bit-or moves (bit-and (shr t 8) empty)))
    ; South-East (+9)
    (set! t (bit-and (shl my 9) md))
    (set! t (bit-or t (bit-and (shl t 9) md)))
    (set! t (bit-or t (bit-and (shl t 9) md)))
    (set! t (bit-or t (bit-and (shl t 9) md)))
    (set! t (bit-or t (bit-and (shl t 9) md)))
    (set! t (bit-or t (bit-and (shl t 9) md)))
    (set! moves (bit-or moves (bit-and (shl t 9) empty)))
    ; South-West (+7)
    (set! t (bit-and (shl my 7) md))
    (set! t (bit-or t (bit-and (shl t 7) md)))
    (set! t (bit-or t (bit-and (shl t 7) md)))
    (set! t (bit-or t (bit-and (shl t 7) md)))
    (set! t (bit-or t (bit-and (shl t 7) md)))
    (set! t (bit-or t (bit-and (shl t 7) md)))
    (set! moves (bit-or moves (bit-and (shl t 7) empty)))
    ; North-East (-7)
    (set! t (bit-and (shr my 7) md))
    (set! t (bit-or t (bit-and (shr t 7) md)))
    (set! t (bit-or t (bit-and (shr t 7) md)))
    (set! t (bit-or t (bit-and (shr t 7) md)))
    (set! t (bit-or t (bit-and (shr t 7) md)))
    (set! t (bit-or t (bit-and (shr t 7) md)))
    (set! moves (bit-or moves (bit-and (shr t 7) empty)))
    ; North-West (-9)
    (set! t (bit-and (shr my 9) md))
    (set! t (bit-or t (bit-and (shr t 9) md)))
    (set! t (bit-or t (bit-and (shr t 9) md)))
    (set! t (bit-or t (bit-and (shr t 9) md)))
    (set! t (bit-or t (bit-and (shr t 9) md)))
    (set! t (bit-or t (bit-and (shr t 9) md)))
    (set! moves (bit-or moves (bit-and (shr t 9) empty)))
    moves))

(define (ab-gen-moves-ref [my : u64] [opp : u64]) : u64
  (let
    [occ : u64 (bit-or my opp)]
    [res : u64 0]
    [r : i64 0]
    (while (< r 8)
      (let
        [c : i64 0]
        (while (< c 8)
          (let
            [sq : i64 (+ (* r 8) c)]
            [bit : u64 (shl (cast 1 : u64) (cast sq : u64))]
            (when
              (= (bit-and occ bit) 0)
              (let
                [legal : bool false]
                [d : i64 0]
                (while (and (< d 8) (not legal))
                  (let
                    [dr : i64 (array-ref ab-dir-dr d)]
                    [dc : i64 (array-ref ab-dir-dc d)]
                    [nr : i64 (+ r dr)]
                    [nc : i64 (+ c dc)]
                    [seen : i64 0]
                    (while (and (>= nr 0) (< nr 8) (>= nc 0) (< nc 8))
                      (let
                        [nsq : i64 (+ (* nr 8) nc)]
                        [nbit : u64 (shl (cast 1 : u64) (cast nsq : u64))]
                        (if (!= (bit-and opp nbit) 0)
                          (let
                            [next-seen : i64 (+ seen 1)]
                            (set! seen next-seen)
                            (set! nr (+ nr dr))
                            (set! nc (+ nc dc)))
                          (let
                            [has-my : bool (!= (bit-and my nbit) 0)]
                            (when (and (> seen 0) has-my) (set! legal true))
                            (break))))))
                  (set! d (+ d 1)))
                (when legal (set! res (bit-or res bit))))))
          (set! c (+ c 1))))
      (set! r (+ r 1)))
    res))

(define (ab-compute-flips [my : u64] [opp : u64] [sq : i64]) : u64
  (let
    [bit : u64 (shl (cast 1 : u64) (cast sq : u64))]
    [mh : u64 (bit-and opp ab-inner-h)]
    [mv : u64 (bit-and opp ab-inner-v)]
    [md : u64 (bit-and opp ab-inner-d)]
    [flips : u64 0]
    [t : u64 (bit-and (shl bit 1) mh)]
    ; East (+1)
    (set! t (bit-or t (bit-and (shl t 1) mh)))
    (set! t (bit-or t (bit-and (shl t 1) mh)))
    (set! t (bit-or t (bit-and (shl t 1) mh)))
    (set! t (bit-or t (bit-and (shl t 1) mh)))
    (set! t (bit-or t (bit-and (shl t 1) mh)))
    (when (!= (bit-and (shl t 1) my) 0) (set! flips (bit-or flips t)))
    ; West (-1)
    (set! t (bit-and (shr bit 1) mh))
    (set! t (bit-or t (bit-and (shr t 1) mh)))
    (set! t (bit-or t (bit-and (shr t 1) mh)))
    (set! t (bit-or t (bit-and (shr t 1) mh)))
    (set! t (bit-or t (bit-and (shr t 1) mh)))
    (set! t (bit-or t (bit-and (shr t 1) mh)))
    (when (!= (bit-and (shr t 1) my) 0) (set! flips (bit-or flips t)))
    ; South (+8)
    (set! t (bit-and (shl bit 8) mv))
    (set! t (bit-or t (bit-and (shl t 8) mv)))
    (set! t (bit-or t (bit-and (shl t 8) mv)))
    (set! t (bit-or t (bit-and (shl t 8) mv)))
    (set! t (bit-or t (bit-and (shl t 8) mv)))
    (set! t (bit-or t (bit-and (shl t 8) mv)))
    (when (!= (bit-and (shl t 8) my) 0) (set! flips (bit-or flips t)))
    ; North (-8)
    (set! t (bit-and (shr bit 8) mv))
    (set! t (bit-or t (bit-and (shr t 8) mv)))
    (set! t (bit-or t (bit-and (shr t 8) mv)))
    (set! t (bit-or t (bit-and (shr t 8) mv)))
    (set! t (bit-or t (bit-and (shr t 8) mv)))
    (set! t (bit-or t (bit-and (shr t 8) mv)))
    (when (!= (bit-and (shr t 8) my) 0) (set! flips (bit-or flips t)))
    ; South-East (+9)
    (set! t (bit-and (shl bit 9) md))
    (set! t (bit-or t (bit-and (shl t 9) md)))
    (set! t (bit-or t (bit-and (shl t 9) md)))
    (set! t (bit-or t (bit-and (shl t 9) md)))
    (set! t (bit-or t (bit-and (shl t 9) md)))
    (set! t (bit-or t (bit-and (shl t 9) md)))
    (when (!= (bit-and (shl t 9) my) 0) (set! flips (bit-or flips t)))
    ; South-West (+7)
    (set! t (bit-and (shl bit 7) md))
    (set! t (bit-or t (bit-and (shl t 7) md)))
    (set! t (bit-or t (bit-and (shl t 7) md)))
    (set! t (bit-or t (bit-and (shl t 7) md)))
    (set! t (bit-or t (bit-and (shl t 7) md)))
    (set! t (bit-or t (bit-and (shl t 7) md)))
    (when (!= (bit-and (shl t 7) my) 0) (set! flips (bit-or flips t)))
    ; North-East (-7)
    (set! t (bit-and (shr bit 7) md))
    (set! t (bit-or t (bit-and (shr t 7) md)))
    (set! t (bit-or t (bit-and (shr t 7) md)))
    (set! t (bit-or t (bit-and (shr t 7) md)))
    (set! t (bit-or t (bit-and (shr t 7) md)))
    (set! t (bit-or t (bit-and (shr t 7) md)))
    (when (!= (bit-and (shr t 7) my) 0) (set! flips (bit-or flips t)))
    ; North-West (-9)
    (set! t (bit-and (shr bit 9) md))
    (set! t (bit-or t (bit-and (shr t 9) md)))
    (set! t (bit-or t (bit-and (shr t 9) md)))
    (set! t (bit-or t (bit-and (shr t 9) md)))
    (set! t (bit-or t (bit-and (shr t 9) md)))
    (set! t (bit-or t (bit-and (shr t 9) md)))
    (when (!= (bit-and (shr t 9) my) 0) (set! flips (bit-or flips t)))
    flips))

(define (ab-compute-zobrist
  [my : u64]
  [opp : u64]
  [side : i32]
  [zob-piece : (& zp (Slice u64))]
  [zob-side : u64]) : u64
  (let
    [black : u64
      (if (= side (cast 0 : i32))
        my
        opp)]
    [white : u64
      (if (= side (cast 0 : i32))
        opp
        my)]
    [h : u64
      (if (= side (cast 0 : i32))
        (cast 0 : u64)
        zob-side)]
    [rem : u64 black]
    (while (!= rem 0)
      (let
        [lsb : u64 (bit-and rem (- (cast 0 : u64) rem))]
        [sq : i64 (ab-tzcnt-lsb lsb)]
        (set! rem (bit-and rem (- rem 1)))
        (set! h (bit-xor h (array-ref zob-piece sq)))))
    (set! rem white)
    (while (!= rem 0)
      (let
        [lsb : u64 (bit-and rem (- (cast 0 : u64) rem))]
        [sq : i64 (ab-tzcnt-lsb lsb)]
        (set! rem (bit-and rem (- rem 1)))
        (set! h (bit-xor h (array-ref zob-piece (+ 64 sq))))))
    h))

(define (ab-apply-move-hash
  [hash : u64]
  [side : i32]
  [sq : i64]
  [flips : u64]
  [zob-piece : (& zp (Slice u64))]
  [zob-flip : (& zf (Slice u64))]
  [zob-side : u64]) : u64
  (let
    [base : i64
      (if (= side (cast 0 : i32))
        0
        64)]
    [h : u64
      (bit-xor (bit-xor hash (array-ref zob-piece (+ base sq))) zob-side)]
    [rem : u64 flips]
    (while (!= rem 0)
      (let
        [lsb : u64 (bit-and rem (- (cast 0 : u64) rem))]
        [fsq : i64 (ab-tzcnt-lsb lsb)]
        (set! rem (bit-and rem (- rem 1)))
        (set! h (bit-xor h (array-ref zob-flip fsq)))))
    h))

(define (ab-terminal-score [my : u64] [opp : u64]) : i32
  (let
    [diff : i64 (- (ab-popcount my) (ab-popcount opp))]
    (cond
      [(> diff 0) (cast (+ ab-score-win diff) : i32)]
      [(< diff 0) (cast (+ (neg ab-score-win) diff) : i32)]
      [else (cast 0 : i32)])))

(define (ab-eval-board [my : u64] [opp : u64]) : i32
  (let
    [my-moves : u64 (ab-gen-moves my opp)]
    [opp-moves : u64 (ab-gen-moves opp my)]
    (when
      (and (= my-moves 0) (= opp-moves 0))
      (return (ab-terminal-score my opp)))
    (let
      [score : i64 0]
      [occ : u64 (bit-or my opp)]
      [empty : u64 (bit-not occ)]
      (set!
        score
        (+
          score
          (*
            120
            (-
              (ab-popcount (bit-and my ab-mask-corner))
              (ab-popcount (bit-and opp ab-mask-corner))))))
      (set!
        score
        (-
          score
          (*
            45
            (-
              (ab-popcount (bit-and my ab-mask-xsq))
              (ab-popcount (bit-and opp ab-mask-xsq))))))
      (set!
        score
        (-
          score
          (*
            25
            (-
              (ab-popcount (bit-and my ab-mask-csq))
              (ab-popcount (bit-and opp ab-mask-csq))))))
      (set!
        score
        (+
          score
          (*
            18
            (-
              (ab-popcount (bit-and my ab-mask-outer-edge))
              (ab-popcount (bit-and opp ab-mask-outer-edge))))))
      (set!
        score
        (+
          score
          (*
            10
            (-
              (ab-popcount (bit-and my ab-mask-center-edge))
              (ab-popcount (bit-and opp ab-mask-center-edge))))))
      (set!
        score
        (+
          score
          (*
            6
            (-
              (ab-popcount (bit-and my ab-mask-inner-center))
              (ab-popcount (bit-and opp ab-mask-inner-center))))))
      (set!
        score
        (+
          score
          (*
            4
            (-
              (ab-popcount (bit-and my ab-mask-inner-ring))
              (ab-popcount (bit-and opp ab-mask-inner-ring))))))
      (set!
        score
        (-
          score
          (*
            6
            (-
              (ab-popcount (bit-and my ab-mask-buffer-ring))
              (ab-popcount (bit-and opp ab-mask-buffer-ring))))))
      (when
        (!= (bit-and occ 0x0000000000000001) 0)
        (let
          [m : u64 0x0000000000000302]
          (set!
            score
            (+
              score
              (*
                40
                (- (ab-popcount (bit-and my m)) (ab-popcount (bit-and opp m))))))))
      (when
        (!= (bit-and occ 0x0000000000000080) 0)
        (let
          [m : u64 0x000000000000c040]
          (set!
            score
            (+
              score
              (*
                40
                (- (ab-popcount (bit-and my m)) (ab-popcount (bit-and opp m))))))))
      (when
        (!= (bit-and occ 0x0100000000000000) 0)
        (let
          [m : u64 0x0203000000000000]
          (set!
            score
            (+
              score
              (*
                40
                (- (ab-popcount (bit-and my m)) (ab-popcount (bit-and opp m))))))))
      (when
        (!= (bit-and occ 0x8000000000000000) 0)
        (let
          [m : u64 0x40c0000000000000]
          (set!
            score
            (+
              score
              (*
                40
                (- (ab-popcount (bit-and my m)) (ab-popcount (bit-and opp m))))))))
      (set!
        score
        (+ score (* 14 (- (ab-popcount my-moves) (ab-popcount opp-moves)))))
      (let
        [empty-adj : u64
          (bit-or
            (bit-or
              (shl (bit-and empty ab-not-h) 1)
              (shr (bit-and empty ab-not-a) 1))
            (bit-or
              (bit-or (shl empty 8) (shr empty 8))
              (bit-or
                (bit-or
                  (shl (bit-and empty ab-not-h) 9)
                  (shl (bit-and empty ab-not-a) 7))
                (bit-or
                  (shr (bit-and empty ab-not-h) 7)
                  (shr (bit-and empty ab-not-a) 9)))))]
        [my-cnt : i64 (ab-popcount my)]
        [opp-cnt : i64 (ab-popcount opp)]
        [total : i64 (+ my-cnt opp-cnt)]
        [disc-w : i64
          (if (>= total 44)
            6
            2)]
        (set!
          score
          (-
            score
            (*
              5
              (-
                (ab-popcount (bit-and my empty-adj))
                (ab-popcount (bit-and opp empty-adj))))))
        (set! score (+ score (* disc-w (- my-cnt opp-cnt))))
        (cast score : i32)))))

(define (ab-negamax
  [my : u64]
  [opp : u64]
  [side : i32]
  [hash : u64]
  [depth : i64]
  [alpha-in : i32]
  [beta-in : i32]
  [tt : (&mut tt (Slice TTEntry))]
  [zob-piece : (& zp (Slice u64))]
  [zob-flip : (& zf (Slice u64))]
  [zob-side : u64]
  [stats : (&mut st SearchStats)]) : i32
  (set! stats.nodes (+ stats.nodes 1))
  (when (<= depth 0) (return (ab-eval-board my opp)))
  (let
    [alpha : i32 alpha-in]
    [beta : i32 beta-in]
    [alpha-orig : i32 alpha-in]
    [beta-orig : i32 beta-in]
    [tt-move : u8 ab-move-none]
    [tt-idx : i64 (cast (bit-and hash ab-tt-mask) : i64)]
    (set! stats.tt-probes (+ stats.tt-probes 1))
    (let
      [probe : (& tt TTEntry) (& (array-ref tt tt-idx))]
      (when
        (and (!= probe.flag ab-tt-none) (= probe.key hash))
        (set! stats.tt-hits (+ stats.tt-hits 1))
        (set! tt-move probe.best-move)
        (when
          (>= (cast probe.depth : i64) depth)
          (let
            [s : i32 probe.score]
            (when
              (= probe.flag ab-tt-exact)
              (set! stats.tt-cutoffs (+ stats.tt-cutoffs 1))
              (return s))
            (when
              (and (= probe.flag ab-tt-lower) (>= s beta))
              (set! stats.tt-cutoffs (+ stats.tt-cutoffs 1))
              (return s))
            (when
              (and (= probe.flag ab-tt-upper) (<= s alpha))
              (set! stats.tt-cutoffs (+ stats.tt-cutoffs 1))
              (return s))))))
    (let
      [moves-bb : u64 (ab-gen-moves my opp)]
      (when
        (= moves-bb 0)
        (let
          [opp-moves : u64 (ab-gen-moves opp my)]
          (when
            (= opp-moves 0)
            (let
              [term : i32 (ab-terminal-score my opp)]
              [slot : (& tt TTEntry) (& (array-ref tt tt-idx))]
              (when
                (or
                  (= slot.flag ab-tt-none)
                  (= slot.key hash)
                  (<= (cast slot.depth : i64) depth))
                (set!
                  (array-ref tt tt-idx)
                  (TTEntry
                    hash
                    term
                    (cast depth : i16)
                    ab-tt-exact
                    ab-move-none)))
              (return term)))
          (set! stats.pass-nodes (+ stats.pass-nodes 1))
          (let
            [pscore : i32
              (neg
                (ab-negamax
                  opp
                  my
                  (- (cast 1 : i32) side)
                  (bit-xor hash zob-side)
                  (- depth 1)
                  (neg beta)
                  (neg alpha)
                  tt
                  zob-piece
                  zob-flip
                  zob-side
                  stats))]
            [pflag : u8
              (cond
                [(<= pscore alpha-orig) ab-tt-upper]
                [(>= pscore beta-orig) ab-tt-lower]
                [else ab-tt-exact])]
            [slot : (& tt TTEntry) (& (array-ref tt tt-idx))]
            (when
              (or
                (= slot.flag ab-tt-none)
                (= slot.key hash)
                (<= (cast slot.depth : i64) depth))
              (set!
                (array-ref tt tt-idx)
                (TTEntry hash pscore (cast depth : i16) pflag ab-move-pass)))
            (return pscore))))
      (let
        [moves : (Array u8 64) (make-array u8 64)]
        [count : i64 0]
        [rem : u64 moves-bb]
        [has-tt-move : bool false]
        (when
          (< tt-move (cast 64 : u8))
          (let
            [tbit : u64 (shl (cast 1 : u64) (cast tt-move : u64))]
            (when
              (= (bit-and rem tbit) 0)
              (io.panic "search_bitboard_ab: illegal tt move"))
            (set! (array-ref moves 0) tt-move)
            (set! count 1)
            (set! rem (bit-and rem (bit-not tbit)))
            (set! has-tt-move true)))
        (while (!= rem 0)
          (let
            [lsb : u64 (bit-and rem (- (cast 0 : u64) rem))]
            [sq : i64 (ab-tzcnt-lsb lsb)]
            (set! rem (bit-and rem (- rem 1)))
            (set! (array-ref moves count) (cast sq : u8))
            (set! count (+ count 1))))
        (when
          (or (!= count (ab-popcount moves-bb)) (<= count 0) (> count 60))
          (io.panic "search_bitboard_ab: move count invariant failed"))
        (let
          [best-score : i32 (neg ab-score-inf)]
          [best-move : u8 (array-ref moves 0)]
          [i : i64 0]
          (while (< i count)
            (when
              (not (and (= i 0) has-tt-move))
              (let
                [best-j : i64 i]
                [best-p : u8
                  (array-ref ab-sq-order (cast (array-ref moves i) : i64))]
                [j : i64 (+ i 1)]
                (while (< j count)
                  (let
                    [p : u8
                      (array-ref ab-sq-order (cast (array-ref moves j) : i64))]
                    (when (> p best-p) (set! best-p p) (set! best-j j)))
                  (set! j (+ j 1)))
                (when
                  (!= best-j i)
                  (let
                    [tmp : u8 (array-ref moves i)]
                    (set! (array-ref moves i) (array-ref moves best-j))
                    (set! (array-ref moves best-j) tmp)))))
            (let
              [sq : i64 (cast (array-ref moves i) : i64)]
              [bit : u64 (shl (cast 1 : u64) (cast sq : u64))]
              [flips : u64 (ab-compute-flips my opp sq)]
              (when
                (or
                  (= flips 0)
                  (!= (bit-and flips opp) flips)
                  (!= (bit-and flips my) 0))
                (io.panic "search_bitboard_ab: illegal move flips"))
              (let
                [next-my : u64 (bit-xor opp flips)]
                [next-opp : u64 (bit-or (bit-or my bit) flips)]
                (when
                  (!= (bit-and next-my next-opp) 0)
                  (io.panic "search_bitboard_ab: overlapping bitboards"))
                (let
                  [next-hash : u64
                    (ab-apply-move-hash
                      hash
                      side
                      sq
                      flips
                      zob-piece
                      zob-flip
                      zob-side)]
                  [score : i32
                    (neg
                      (ab-negamax
                        next-my
                        next-opp
                        (- (cast 1 : i32) side)
                        next-hash
                        (- depth 1)
                        (neg beta)
                        (neg alpha)
                        tt
                        zob-piece
                        zob-flip
                        zob-side
                        stats))]
                  (when
                    (> score best-score)
                    (set! best-score score)
                    (set! best-move (cast sq : u8)))
                  (when (> score alpha) (set! alpha score))
                  (when
                    (>= alpha beta)
                    (set! stats.beta-cutoffs (+ stats.beta-cutoffs 1))
                    (break)))))
            (set! i (+ i 1)))
          (when
            (or (< best-score (neg ab-score-max)) (> best-score ab-score-max))
            (io.panic "search_bitboard_ab: score out of bounds"))
          (let
            [flag : u8
              (cond
                [(<= best-score alpha-orig) ab-tt-upper]
                [(>= best-score beta-orig) ab-tt-lower]
                [else ab-tt-exact])]
            (when
              (and
                (= flag ab-tt-exact)
                (not (and (> best-score alpha-orig) (< best-score beta-orig))))
              (io.panic "search_bitboard_ab: exact bound invariant failed"))
            (when
              (and (= flag ab-tt-lower) (< best-score beta-orig))
              (io.panic "search_bitboard_ab: lower bound invariant failed"))
            (when
              (and (= flag ab-tt-upper) (> best-score alpha-orig))
              (io.panic "search_bitboard_ab: upper bound invariant failed"))
            (let
              [slot : (& tt TTEntry) (& (array-ref tt tt-idx))]
              (when
                (or
                  (= slot.flag ab-tt-none)
                  (= slot.key hash)
                  (<= (cast slot.depth : i64) depth))
                (set!
                  (array-ref tt tt-idx)
                  (TTEntry hash best-score (cast depth : i16) flag best-move)))))
          best-score)))))

(define (ab-negamax-no-tt
  [my : u64]
  [opp : u64]
  [depth : i64]
  [alpha-in : i32]
  [beta-in : i32]) : i32
  (when (<= depth 0) (return (ab-eval-board my opp)))
  (let
    [moves-bb : u64 (ab-gen-moves my opp)]
    (when
      (= moves-bb 0)
      (when (= (ab-gen-moves opp my) 0) (return (ab-terminal-score my opp)))
      (return
        (neg (ab-negamax-no-tt opp my (- depth 1) (neg beta-in) (neg alpha-in)))))
    (let
      [moves : (Array u8 64) (make-array u8 64)]
      [count : i64 0]
      [rem : u64 moves-bb]
      (while (!= rem 0)
        (let
          [lsb : u64 (bit-and rem (- (cast 0 : u64) rem))]
          [sq : i64 (ab-tzcnt-lsb lsb)]
          (set! rem (bit-and rem (- rem 1)))
          (set! (array-ref moves count) (cast sq : u8))
          (set! count (+ count 1))))
      (let
        [alpha : i32 alpha-in]
        [beta : i32 beta-in]
        [best-score : i32 (neg ab-score-inf)]
        [i : i64 0]
        (while (< i count)
          (let
            [sq : i64 (cast (array-ref moves i) : i64)]
            [bit : u64 (shl (cast 1 : u64) (cast sq : u64))]
            [flips : u64 (ab-compute-flips my opp sq)]
            [next-my : u64 (bit-xor opp flips)]
            [next-opp : u64 (bit-or (bit-or my bit) flips)]
            [score : i32
              (neg
                (ab-negamax-no-tt
                  next-my
                  next-opp
                  (- depth 1)
                  (neg beta)
                  (neg alpha)))]
            (when (> score best-score) (set! best-score score))
            (when (> score alpha) (set! alpha score))
            (when (>= alpha beta) (break)))
          (set! i (+ i 1)))
        best-score))))

(define (ab-search-root
  [pos : (& p Position)]
  [depth : i64]
  [tt : (&mut tt (Slice TTEntry))]
  [zob-piece : (& zp (Slice u64))]
  [zob-flip : (& zf (Slice u64))]
  [zob-side : u64]
  [stats : (&mut st SearchStats)]) : RootResult
  (let
    [my : u64 pos.my]
    [opp : u64 pos.opp]
    [side : i32 pos.side]
    [hash : u64 pos.hash]
    (set! stats.nodes (+ stats.nodes 1))
    (let
      [moves-bb : u64 (ab-gen-moves my opp)]
      (when
        (= moves-bb 0)
        (when
          (= (ab-gen-moves opp my) 0)
          (return
            (RootResult (ab-terminal-score my opp) (cast ab-move-none : i32))))
        (set! stats.pass-nodes (+ stats.pass-nodes 1))
        (let
          [pscore : i32
            (neg
              (ab-negamax
                opp
                my
                (- (cast 1 : i32) side)
                (bit-xor hash zob-side)
                (- depth 1)
                (neg ab-score-inf)
                ab-score-inf
                tt
                zob-piece
                zob-flip
                zob-side
                stats))]
          [tt-idx : i64 (cast (bit-and hash ab-tt-mask) : i64)]
          (set!
            (array-ref tt tt-idx)
            (TTEntry hash pscore (cast depth : i16) ab-tt-exact ab-move-pass))
          (return (RootResult pscore (cast ab-move-pass : i32)))))
      (let
        [tt-move : u8 ab-move-none]
        [tt-idx : i64 (cast (bit-and hash ab-tt-mask) : i64)]
        (set! stats.tt-probes (+ stats.tt-probes 1))
        (let
          [probe : (& tt TTEntry) (& (array-ref tt tt-idx))]
          (when
            (and (!= probe.flag ab-tt-none) (= probe.key hash))
            (set! stats.tt-hits (+ stats.tt-hits 1))
            (set! tt-move probe.best-move)))
        (let
          [moves : (Array u8 64) (make-array u8 64)]
          [count : i64 0]
          [rem : u64 moves-bb]
          [has-tt-move : bool false]
          (when
            (< tt-move (cast 64 : u8))
            (let
              [tbit : u64 (shl (cast 1 : u64) (cast tt-move : u64))]
              (when
                (= (bit-and rem tbit) 0)
                (io.panic "search_bitboard_ab: illegal root tt move"))
              (set! (array-ref moves 0) tt-move)
              (set! count 1)
              (set! rem (bit-and rem (bit-not tbit)))
              (set! has-tt-move true)))
          (while (!= rem 0)
            (let
              [lsb : u64 (bit-and rem (- (cast 0 : u64) rem))]
              [sq : i64 (ab-tzcnt-lsb lsb)]
              (set! rem (bit-and rem (- rem 1)))
              (set! (array-ref moves count) (cast sq : u8))
              (set! count (+ count 1))))
          (let
            [alpha : i32 (neg ab-score-inf)]
            [beta : i32 ab-score-inf]
            [best-score : i32 (neg ab-score-inf)]
            [best-move : u8 (array-ref moves 0)]
            [i : i64 0]
            (while (< i count)
              (when
                (not (and (= i 0) has-tt-move))
                (let
                  [best-j : i64 i]
                  [best-p : u8
                    (array-ref ab-sq-order (cast (array-ref moves i) : i64))]
                  [j : i64 (+ i 1)]
                  (while (< j count)
                    (let
                      [p : u8
                        (array-ref ab-sq-order (cast (array-ref moves j) : i64))]
                      (when (> p best-p) (set! best-p p) (set! best-j j)))
                    (set! j (+ j 1)))
                  (when
                    (!= best-j i)
                    (let
                      [tmp : u8 (array-ref moves i)]
                      (set! (array-ref moves i) (array-ref moves best-j))
                      (set! (array-ref moves best-j) tmp)))))
              (let
                [sq : i64 (cast (array-ref moves i) : i64)]
                [bit : u64 (shl (cast 1 : u64) (cast sq : u64))]
                [flips : u64 (ab-compute-flips my opp sq)]
                (when
                  (or
                    (= flips 0)
                    (!= (bit-and flips opp) flips)
                    (!= (bit-and flips my) 0))
                  (io.panic "search_bitboard_ab: illegal root move flips"))
                (let
                  [next-my : u64 (bit-xor opp flips)]
                  [next-opp : u64 (bit-or (bit-or my bit) flips)]
                  [next-hash : u64
                    (ab-apply-move-hash
                      hash
                      side
                      sq
                      flips
                      zob-piece
                      zob-flip
                      zob-side)]
                  [score : i32
                    (neg
                      (ab-negamax
                        next-my
                        next-opp
                        (- (cast 1 : i32) side)
                        next-hash
                        (- depth 1)
                        (neg beta)
                        (neg alpha)
                        tt
                        zob-piece
                        zob-flip
                        zob-side
                        stats))]
                  (when
                    (> score best-score)
                    (set! best-score score)
                    (set! best-move (cast sq : u8)))
                  (when (> score alpha) (set! alpha score))))
              (set! i (+ i 1)))
            (when
              (or (< best-score (neg ab-score-max)) (> best-score ab-score-max))
              (io.panic "search_bitboard_ab: root score out of bounds"))
            (when
              (=
                (bit-and moves-bb (shl (cast 1 : u64) (cast best-move : u64)))
                0)
              (io.panic "search_bitboard_ab: root best move not legal"))
            (set!
              (array-ref tt tt-idx)
              (TTEntry hash best-score (cast depth : i16) ab-tt-exact best-move))
            (let
              [chk : (& tt TTEntry) (& (array-ref tt tt-idx))]
              (when
                (or
                  (!= chk.key hash)
                  (!= chk.flag ab-tt-exact)
                  (!= chk.score best-score)
                  (!= chk.best-move best-move)
                  (!= (cast chk.depth : i64) depth))
                (io.panic "search_bitboard_ab: root tt post-condition failed")))
            (RootResult best-score (cast best-move : i32))))))))

(define (ab-self-check-bitops) : unit
  (when
    (or
      (!= (ab-popcount 0) 0)
      (!= (ab-popcount 0xffffffffffffffff) 64)
      (!= (ab-popcount 0x5555555555555555) 32)
      (!= (ab-popcount ab-mask-corner) 4))
    (io.panic "search_bitboard_ab: popcount self-check failed"))
  (let
    [sq : i64 0]
    (while (< sq 64)
      (let
        [bit : u64 (shl (cast 1 : u64) (cast sq : u64))]
        (when
          (or (!= (ab-popcount bit) 1) (!= (ab-tzcnt-lsb bit) sq))
          (io.panic "search_bitboard_ab: tzcnt self-check failed")))
      (set! sq (+ sq 1))))
  (let
    [masks : (Array u64 8)
      (array
        ab-mask-corner
        ab-mask-xsq
        ab-mask-csq
        ab-mask-outer-edge
        ab-mask-center-edge
        ab-mask-inner-center
        ab-mask-inner-ring
        ab-mask-buffer-ring)]
    [cover : u64 0]
    [i : i64 0]
    (while (< i 8)
      (let
        [m : u64 (array-ref masks i)]
        (when
          (!= (bit-and cover m) 0)
          (io.panic "search_bitboard_ab: eval mask overlap"))
        (set! cover (bit-or cover m)))
      (set! i (+ i 1)))
    (when
      (!= cover 0xffffffffffffffff)
      (io.panic "search_bitboard_ab: eval mask incomplete"))))

(define (ab-clear-tt [tt : (&mut tt (Slice TTEntry))]) : unit
  (let
    [i : i64 0]
    [empty : TTEntry
      (TTEntry 0 (cast 0 : i32) (cast 0 : i16) ab-tt-none ab-move-none)]
    (while (< i ab-tt-size)
      (set! (array-ref tt i) empty)
      (set! i (+ i 1)))))

(define (ab-zero-tt [n : i64]) : ttvec.Vec
  (let
    [v : ttvec.Vec (ttvec.with-capacity n)]
    [empty : TTEntry
      (TTEntry 0 (cast 0 : i32) (cast 0 : i16) ab-tt-none ab-move-none)]
    [i : i64 0]
    (while (< i n)
      (ttvec.push! v empty)
      (set! i (+ i 1)))
    v))

(define (ab-zero-u64 [n : i64]) : u64vec.Vec
  (let
    [v : u64vec.Vec (u64vec.with-capacity n)]
    [i : i64 0]
    (while (< i n)
      (u64vec.push! v 0)
      (set! i (+ i 1)))
    v))

(define (ab-zero-positions [n : i64]) : posvec.Vec
  (let
    [v : posvec.Vec (posvec.with-capacity n)]
    [empty : Position (Position 0 0 0 (cast 0 : i32) (cast 0 : i32))]
    [i : i64 0]
    (while (< i n)
      (posvec.push! v empty)
      (set! i (+ i 1)))
    v))

(define (ab-generate-position
  [seed : u64]
  [target-plies : i64]
  [zob-piece : (& zp (Slice u64))]
  [zob-flip : (& zf (Slice u64))]
  [zob-side : u64]) : Position
  (let
    [my : u64 (bit-or (shl (cast 1 : u64) 28) (shl (cast 1 : u64) 35))]
    [opp : u64 (bit-or (shl (cast 1 : u64) 27) (shl (cast 1 : u64) 36))]
    [side : i32 (cast 0 : i32)]
    [hash : u64 (ab-compute-zobrist my opp side zob-piece zob-side)]
    [rng : u64 (ab-splitmix seed)]
    [ply : i32 (cast 0 : i32)]
    [step : i64 0]
    (while (< step target-plies)
      (let
        [moves-bb : u64 (ab-gen-moves my opp)]
        [ref-bb : u64 (ab-gen-moves-ref my opp)]
        (when
          (!= moves-bb ref-bb)
          (io.panic "search_bitboard_ab: gen_moves mismatch during generation"))
        (if (= moves-bb 0)
          (let
            [opp-moves : u64 (ab-gen-moves opp my)]
            (when (= opp-moves 0) (break))
            (let
              [tmp : u64 my]
              (set! my opp)
              (set! opp tmp)
              (set! side (- (cast 1 : i32) side))
              (set! hash (bit-xor hash zob-side))
              (set! ply (+ ply (cast 1 : i32)))))
          (let
            [moves : (Array u8 64) (make-array u8 64)]
            [count : i64 0]
            [rem : u64 moves-bb]
            (while (!= rem 0)
              (let
                [lsb : u64 (bit-and rem (- (cast 0 : u64) rem))]
                [sq : i64 (ab-tzcnt-lsb lsb)]
                (set! rem (bit-and rem (- rem 1)))
                (set! (array-ref moves count) (cast sq : u8))
                (set! count (+ count 1))))
            (set! rng (ab-splitmix rng))
            (let
              [pick : i64 (cast (% rng (cast count : u64)) : i64)]
              [sq : i64 (cast (array-ref moves pick) : i64)]
              [bit : u64 (shl (cast 1 : u64) (cast sq : u64))]
              [flips : u64 (ab-compute-flips my opp sq)]
              [before-discs : i64 (ab-popcount (bit-or my opp))]
              (when
                (or
                  (= flips 0)
                  (!= (bit-and flips opp) flips)
                  (!= (bit-and flips my) 0))
                (io.panic "search_bitboard_ab: invalid flips during generation"))
              (let
                [next-my : u64 (bit-xor opp flips)]
                [next-opp : u64 (bit-or (bit-or my bit) flips)]
                [next-hash : u64
                  (ab-apply-move-hash
                    hash
                    side
                    sq
                    flips
                    zob-piece
                    zob-flip
                    zob-side)]
                (when
                  (or
                    (!= (bit-and next-my next-opp) 0)
                    (!=
                      (ab-popcount (bit-or next-my next-opp))
                      (+ before-discs 1)))
                  (io.panic "search_bitboard_ab: disc count invariant failed"))
                (set! my next-my)
                (set! opp next-opp)
                (set! side (- (cast 1 : i32) side))
                (set! hash next-hash)
                (set! ply (+ ply (cast 1 : i32)))
                (when
                  (!= hash (ab-compute-zobrist my opp side zob-piece zob-side))
                  (io.panic "search_bitboard_ab: incremental zobrist mismatch")))))))
      (set! step (+ step 1)))
    (Position my opp hash side ply)))

(define (ab-advance-position
  [pos : (& p Position)]
  [best-move : i32]
  [fallback-seed : u64]
  [fallback-plies : i64]
  [zob-piece : (& zp (Slice u64))]
  [zob-flip : (& zf (Slice u64))]
  [zob-side : u64]) : Position
  (when
    (= best-move (cast ab-move-none : i32))
    (return
      (ab-generate-position
        fallback-seed
        fallback-plies
        zob-piece
        zob-flip
        zob-side)))
  (when
    (= best-move (cast ab-move-pass : i32))
    (let
      [next-hash : u64 (bit-xor pos.hash zob-side)]
      [next-side : i32 (- (cast 1 : i32) pos.side)]
      (when
        (!=
          next-hash
          (ab-compute-zobrist pos.opp pos.my next-side zob-piece zob-side))
        (io.panic "search_bitboard_ab: pass zobrist mismatch"))
      (return
        (Position pos.opp pos.my next-hash next-side (+ pos.ply (cast 1 : i32))))))
  (let
    [sq : i64 (cast best-move : i64)]
    [bit : u64 (shl (cast 1 : u64) (cast sq : u64))]
    [flips : u64 (ab-compute-flips pos.my pos.opp sq)]
    (when
      (or
        (= flips 0)
        (!= (bit-and flips pos.opp) flips)
        (!= (bit-and flips pos.my) 0))
      (io.panic "search_bitboard_ab: illegal advance move"))
    (let
      [next-my : u64 (bit-xor pos.opp flips)]
      [next-opp : u64 (bit-or (bit-or pos.my bit) flips)]
      [next-side : i32 (- (cast 1 : i32) pos.side)]
      [next-hash : u64
        (ab-apply-move-hash
          pos.hash
          pos.side
          sq
          flips
          zob-piece
          zob-flip
          zob-side)]
      (when
        (!=
          next-hash
          (ab-compute-zobrist next-my next-opp next-side zob-piece zob-side))
        (io.panic "search_bitboard_ab: advance zobrist mismatch"))
      (when
        (>= (ab-popcount (bit-or next-my next-opp)) 54)
        (return
          (ab-generate-position
            fallback-seed
            fallback-plies
            zob-piece
            zob-flip
            zob-side)))
      (Position next-my next-opp next-hash next-side (+ pos.ply (cast 1 : i32))))))

(define (ab-bench [num-positions : i64] [depth : i64] [rounds : i64]) : u64
  (when
    (or (<= num-positions 0) (<= depth 0) (<= rounds 0))
    (return ab-hash-basis))
  (when (> depth 12) (io.panic "search_bitboard_ab: depth exceeds limit"))
  (ab-self-check-bitops)
  (let
    [tt : ttvec.Vec (ab-zero-tt ab-tt-size)]
    [zob-piece : u64vec.Vec (ab-zero-u64 128)]
    [zob-flip : u64vec.Vec (ab-zero-u64 64)]
    [positions : posvec.Vec (ab-zero-positions num-positions)]
    [zseed : u64 0x243f6a8885a308d3]
    [zob-side : u64 0]
    (let
      [zpv : (&mut zob-piece (Slice u64)) (u64vec.view-mut (&mut zob-piece))]
      [i : i64 0]
      (while (< i 128)
        (set! zseed (ab-splitmix zseed))
        (set! (array-ref zpv i) zseed)
        (set! i (+ i 1))))
    (let
      [zpv : (& zob-piece (Slice u64)) (u64vec.view (& zob-piece))]
      [zfv : (&mut zob-flip (Slice u64)) (u64vec.view-mut (&mut zob-flip))]
      [i : i64 0]
      (while (< i 64)
        (set!
          (array-ref zfv i)
          (bit-xor (array-ref zpv i) (array-ref zpv (+ 64 i))))
        (set! i (+ i 1))))
    (set! zob-side (ab-splitmix zseed))
    (let
      [zpv : (& zob-piece (Slice u64)) (u64vec.view (& zob-piece))]
      [zfv : (& zob-flip (Slice u64)) (u64vec.view (& zob-flip))]
      [posv : (&mut positions (Slice Position))
        (posvec.view-mut (&mut positions))]
      [p : i64 0]
      (while (< p num-positions)
        (let
          [seed : u64
            (+ 0x517cc1b727220a95 (* (cast (+ p 1) : u64) 0x9e3779b97f4a7c15))]
          [target-plies : i64 (+ 14 (% p 13))]
          (set!
            (array-ref posv p)
            (ab-generate-position seed target-plies zpv zfv zob-side)))
        (set! p (+ p 1))))
    (let
      [vdepth : i64
        (if (< depth 4)
          depth
          4)]
      [cold-stats : SearchStats (SearchStats 0 0 0 0 0 0)]
      [warm-stats : SearchStats (SearchStats 0 0 0 0 0 0)]
      [acc : u64 ab-hash-basis]
      (ab-clear-tt (ttvec.view-mut (&mut tt)))
      (let
        [pos0 : Position (array-ref (posvec.view (& positions)) 0)]
        [cold-res : RootResult
          (ab-search-root
            (& pos0)
            vdepth
            (ttvec.view-mut (&mut tt))
            (u64vec.view (& zob-piece))
            (u64vec.view (& zob-flip))
            zob-side
            (&mut cold-stats))]
        [warm-res : RootResult
          (ab-search-root
            (& pos0)
            vdepth
            (ttvec.view-mut (&mut tt))
            (u64vec.view (& zob-piece))
            (u64vec.view (& zob-flip))
            zob-side
            (&mut warm-stats))]
        [ref-score : i32
          (ab-negamax-no-tt
            pos0.my
            pos0.opp
            vdepth
            (neg ab-score-inf)
            ab-score-inf)]
        (when
          (or (!= cold-res.score ref-score) (!= warm-res.score ref-score))
          (io.panic "search_bitboard_ab: tt score mismatch vs no-tt reference"))
        (when
          (and
            (>= vdepth 2)
            (or
              (= warm-stats.tt-cutoffs 0)
              (> warm-stats.nodes cold-stats.nodes)))
          (io.panic "search_bitboard_ab: warm tt invariant failed"))
        (ab-clear-tt (ttvec.view-mut (&mut tt)))
        (set! acc (ab-mix acc (cast (cast ref-score : i64) : u64))))
      (let
        [round : i64 0]
        (while (< round rounds)
          (let
            [p : i64 0]
            (while (< p num-positions)
              (let
                [cur : Position (array-ref (posvec.view (& positions)) p)]
                [zpv : (& zob-piece (Slice u64)) (u64vec.view (& zob-piece))]
                [zfv : (& zob-flip (Slice u64)) (u64vec.view (& zob-flip))]
                (when
                  (!=
                    (ab-gen-moves cur.my cur.opp)
                    (ab-gen-moves-ref cur.my cur.opp))
                  (io.panic "search_bitboard_ab: root gen_moves mismatch"))
                (when
                  (!=
                    cur.hash
                    (ab-compute-zobrist cur.my cur.opp cur.side zpv zob-side))
                  (io.panic "search_bitboard_ab: root zobrist mismatch"))
                (let
                  [stats : SearchStats (SearchStats 0 0 0 0 0 0)]
                  [res : RootResult
                    (ab-search-root
                      (& cur)
                      depth
                      (ttvec.view-mut (&mut tt))
                      zpv
                      zfv
                      zob-side
                      (&mut stats))]
                  (when
                    (or
                      (= stats.nodes 0)
                      (> stats.tt-hits stats.tt-probes)
                      (> stats.tt-cutoffs stats.tt-hits)
                      (> stats.beta-cutoffs stats.nodes)
                      (> stats.pass-nodes stats.nodes))
                    (io.panic
                      "search_bitboard_ab: search stats invariant failed"))
                  (set! acc (ab-mix acc cur.hash))
                  (set! acc (ab-mix acc (cast (cast res.score : i64) : u64)))
                  (set!
                    acc
                    (ab-mix acc (cast (cast res.best-move : i64) : u64)))
                  (set! acc (ab-mix acc stats.nodes))
                  (set! acc (ab-mix acc stats.tt-hits))
                  (set! acc (ab-mix acc stats.tt-cutoffs))
                  (set! acc (ab-mix acc stats.beta-cutoffs))
                  (set! acc (ab-mix acc stats.pass-nodes))
                  (let
                    [fb-seed : u64
                      (+
                        0xa0761d6478bd642f
                        (*
                          (cast (+ (+ (* round num-positions) p) 1) : u64)
                          0x9e3779b97f4a7c15))]
                    [fb-plies : i64 (+ 16 (% (+ round p) 11))]
                    [next-pos : Position
                      (ab-advance-position
                        (& cur)
                        res.best-move
                        fb-seed
                        fb-plies
                        zpv
                        zfv
                        zob-side)]
                    (set!
                      (array-ref (posvec.view-mut (&mut positions)) p)
                      next-pos))))
              (set! p (+ p 1))))
          (set! round (+ round 1))))
      acc)))

(define (main) : i64
  (let
    [num-positions : i64 (string.>int (io.arg 1))]
    [depth : i64 (string.>int (io.arg 2))]
    [rounds : i64 (string.>int (io.arg 3))]
    (io.println "{}" (ab-bench num-positions depth rounds))
    0))