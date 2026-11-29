;# benchmarks/ray_bvh_trace/bench.tl - Flat-array SAH BVH + 1-bounce ray tracer.
;#
;# Equivalent to benchmarks/ray_bvh_trace/baseline.c. Each round builds a
;# deterministic 3D scene of `tri_count` triangles (72 enclosure triangles plus
;# skewed 8-triangle octahedra with round-dependent bounded motion), constructs
;# a flat-array 8-bin SAH BVH (`BvhNode` 32 bytes each, `Tri` 48 bytes each),
;# validates BVH structural invariants, traces `img_size x img_size` primary
;# rays and 1-bounce reflected rays using an `f32` AABB slab test,
;# Moller-Trumbore ray-triangle intersection, and an explicit fixed-size 64-slot
;# traversal stack with near-first ordering, checks hit/depth and brute-force
;# spot-check invariants, and folds hit IDs and exact IEEE-754 binary32 bit
;# patterns into a wrapping 64-bit FNV-1a checksum.
(import stdlib.io)
(import stdlib.math)
(import stdlib.string)
(import stdlib.vector)

(defstruct Tri
  (v0x f32)
  (v0y f32)
  (v0z f32)
  (e1x f32)
  (e1y f32)
  (e1z f32)
  (e2x f32)
  (e2y f32)
  (e2z f32)
  (nx f32)
  (ny f32)
  (nz f32))

(defstruct TriMeta
  (min-x f32)
  (min-y f32)
  (min-z f32)
  (max-x f32)
  (max-y f32)
  (max-z f32)
  (cx f32)
  (cy f32)
  (cz f32))

(defstruct BvhNode
  (min-x f32)
  (min-y f32)
  (min-z f32)
  (max-x f32)
  (max-y f32)
  (max-z f32)
  (left-first i32)
  (count i32))

(defstruct Hit
  (t f32)
  (u f32)
  (v f32)
  (tri-id i32))

(defstruct BuildState
  (node-count i32)
  (max-depth i32))

(defstruct SahBin
  (min-x f32)
  (min-y f32)
  (min-z f32)
  (max-x f32)
  (max-y f32)
  (max-z f32)
  (count i32))

(import (vector.vector Tri core) as trivec)
(import (vector.vector TriMeta core) as metavec)
(import (vector.vector BvhNode core) as nodevec)
(import (vector.vector i32 core) as i32vec)
(import (vector.vector f32 core) as f32vec)

(define rb-hash-basis : u64
  0xcbf29ce484222325)
(define rb-hash-prime : u64
  1099511628211)
(define rb-tmax : f32
  (cast 1048576.0 : f32))
(define rb-neg-tmax : f32
  (cast -1048576.0 : f32))
(define rb-eps : f32
  (cast 0.0000152587890625 : f32))
(define rb-det-eps : f32
  (cast 0.00000095367431640625 : f32))
(define rb-bounce-bias : f32
  (cast 0.0009765625 : f32))
(define rb-sah-eps : f32
  (cast 0.0000152587890625 : f32))

(define (rb-mix [h : u64] [v : u64]) : u64
  (* (bit-xor h v) rb-hash-prime))

(define (rb-splitmix [x : u64]) : u64
  (let
    [z : u64 (+ x 0x9e3779b97f4a7c15)]
    (set! z (* (bit-xor z (shr z 30)) 0xbf58476d1ce4e5b9))
    (set! z (* (bit-xor z (shr z 27)) 0x94d049bb133111eb))
    (bit-xor z (shr z 31))))

(define (rb-f32-min [a : f32] [b : f32]) : f32
  (if (< a b)
    a
    b))

(define (rb-f32-max [a : f32] [b : f32]) : f32
  (if (> a b)
    a
    b))

(define (rb-f32-abs [x : f32]) : f32
  (if (< x (cast 0.0 : f32))
    (neg x)
    x))

(define (rb-safe-inv [d : f32]) : f32
  (let
    [ad : f32 (rb-f32-abs d)]
    (if (< ad rb-det-eps)
      (if (< d (cast 0.0 : f32))
        rb-neg-tmax
        rb-tmax)
      (/ (cast 1.0 : f32) d))))

(define (rb-rng-unit [state : u64]) : f32
  (let
    [u : i32 (cast (bit-and (shr state 48) 1023) : i32)]
    (* (cast u : f32) (cast 0.0009765625 : f32))))

(define (rb-rng-signed [state : u64]) : f32
  (- (* (rb-rng-unit state) (cast 2.0 : f32)) (cast 1.0 : f32)))

(define (rb-half-area
  [min-x : f32]
  [min-y : f32]
  [min-z : f32]
  [max-x : f32]
  [max-y : f32]
  [max-z : f32]) : f32
  (let
    [dx : f32 (- max-x min-x)]
    [dy : f32 (- max-y min-y)]
    [dz : f32 (- max-z min-z)]
    (+ (+ (* dx dy) (* dy dz)) (* dz dx))))

(define (rb-zero-tris [n : i64]) : trivec.Vec
  (let
    [v : trivec.Vec (trivec.with-capacity n)]
    [z : f32 (cast 0.0 : f32)]
    [i : i64 0]
    (while (< i n)
      (trivec.push! v (Tri z z z z z z z z z z z z))
      (set! i (+ i 1)))
    v))

(define (rb-zero-metas [n : i64]) : metavec.Vec
  (let
    [v : metavec.Vec (metavec.with-capacity n)]
    [z : f32 (cast 0.0 : f32)]
    [i : i64 0]
    (while (< i n)
      (metavec.push! v (TriMeta z z z z z z z z z))
      (set! i (+ i 1)))
    v))

(define (rb-zero-nodes [n : i64]) : nodevec.Vec
  (let
    [v : nodevec.Vec (nodevec.with-capacity n)]
    [z : f32 (cast 0.0 : f32)]
    [zi : i32 (cast 0 : i32)]
    [i : i64 0]
    (while (< i n)
      (nodevec.push! v (BvhNode z z z z z z zi zi))
      (set! i (+ i 1)))
    v))

(define (rb-zero-i32-vec [n : i64]) : i32vec.Vec
  (let
    [v : i32vec.Vec (i32vec.with-capacity n)]
    [zi : i32 (cast 0 : i32)]
    [i : i64 0]
    (while (< i n)
      (i32vec.push! v zi)
      (set! i (+ i 1)))
    v))

(define (rb-zero-f32-vec [n : i64]) : f32vec.Vec
  (let
    [v : f32vec.Vec (f32vec.with-capacity n)]
    [z : f32 (cast 0.0 : f32)]
    [i : i64 0]
    (while (< i n)
      (f32vec.push! v z)
      (set! i (+ i 1)))
    v))

(define (rb-set-tri
  [tris : (&mut tris (Slice Tri))]
  [metas : (&mut metas (Slice TriMeta))]
  [idx : i64]
  [x0 : f32]
  [y0 : f32]
  [z0 : f32]
  [x1 : f32]
  [y1 : f32]
  [z1 : f32]
  [x2 : f32]
  [y2 : f32]
  [z2 : f32]) : unit
  (let
    [e1x : f32 (- x1 x0)]
    [e1y : f32 (- y1 y0)]
    [e1z : f32 (- z1 z0)]
    [e2x : f32 (- x2 x0)]
    [e2y : f32 (- y2 y0)]
    [e2z : f32 (- z2 z0)]
    [nx : f32 (- (* e1y e2z) (* e1z e2y))]
    [ny : f32 (- (* e1z e2x) (* e1x e2z))]
    [nz : f32 (- (* e1x e2y) (* e1y e2x))]
    [min-x : f32 (rb-f32-min x0 (rb-f32-min x1 x2))]
    [min-y : f32 (rb-f32-min y0 (rb-f32-min y1 y2))]
    [min-z : f32 (rb-f32-min z0 (rb-f32-min z1 z2))]
    [max-x : f32 (rb-f32-max x0 (rb-f32-max x1 x2))]
    [max-y : f32 (rb-f32-max y0 (rb-f32-max y1 y2))]
    [max-z : f32 (rb-f32-max z0 (rb-f32-max z1 z2))]
    [half : f32 (cast 0.5 : f32)]
    (set! (array-ref tris idx) (Tri x0 y0 z0 e1x e1y e1z e2x e2y e2z nx ny nz))
    (set!
      (array-ref metas idx)
      (TriMeta
        min-x
        min-y
        min-z
        max-x
        max-y
        max-z
        (* (+ min-x max-x) half)
        (* (+ min-y max-y) half)
        (* (+ min-z max-z) half)))))

(define (rb-add-quad
  [tris : (&mut tris (Slice Tri))]
  [metas : (&mut metas (Slice TriMeta))]
  [idx : i64]
  [limit : i64]
  [ax : f32]
  [ay : f32]
  [az : f32]
  [bx : f32]
  [by : f32]
  [bz : f32]
  [cx : f32]
  [cy : f32]
  [cz : f32]
  [dx : f32]
  [dy : f32]
  [dz : f32]) : i64
  (let
    [cur : i64 idx]
    (when
      (< cur limit)
      (rb-set-tri tris metas cur ax ay az bx by bz cx cy cz)
      (set! cur (+ cur 1)))
    (when
      (< cur limit)
      (rb-set-tri tris metas cur ax ay az cx cy cz dx dy dz)
      (set! cur (+ cur 1)))
    cur))

(define (rb-build-scene
  [tris : (&mut tris (Slice Tri))]
  [metas : (&mut metas (Slice TriMeta))]
  [tri-count : i64]
  [round : i64]) : unit
  (let
    [idx : i64 0]
    [iz : i64 0]
    ;; Floor: 4 x 4 quads = 32 triangles at y = -2.25.
    (while (< iz 4)
      (let
        [z0 : f32 (+ (cast -2.5 : f32) (* (cast iz : f32) (cast 2.0 : f32)))]
        [z1 : f32 (+ z0 (cast 2.0 : f32))]
        [ix : i64 0]
        (while (< ix 4)
          (let
            [x0 : f32
              (+ (cast -4.5 : f32) (* (cast ix : f32) (cast 2.25 : f32)))]
            [x1 : f32 (+ x0 (cast 2.25 : f32))]
            [fy : f32 (cast -2.25 : f32)]
            (set!
              idx
              (rb-add-quad
                tris
                metas
                idx
                tri-count
                x0
                fy
                z0
                x1
                fy
                z0
                x1
                fy
                z1
                x0
                fy
                z1)))
          (set! ix (+ ix 1))))
      (set! iz (+ iz 1)))
    ;; Back wall: 4 x 3 quads = 24 triangles at z = 5.5.
    (let
      [iy : i64 0]
      (while (< iy 3)
        (let
          [y0 : f32 (+ (cast -2.25 : f32) (* (cast iy : f32) (cast 2.0 : f32)))]
          [y1 : f32 (+ y0 (cast 2.0 : f32))]
          [ix : i64 0]
          (while (< ix 4)
            (let
              [x0 : f32
                (+ (cast -4.5 : f32) (* (cast ix : f32) (cast 2.25 : f32)))]
              [x1 : f32 (+ x0 (cast 2.25 : f32))]
              [bz : f32 (cast 5.5 : f32)]
              (set!
                idx
                (rb-add-quad
                  tris
                  metas
                  idx
                  tri-count
                  x0
                  y0
                  bz
                  x1
                  y0
                  bz
                  x1
                  y1
                  bz
                  x0
                  y1
                  bz)))
            (set! ix (+ ix 1))))
        (set! iy (+ iy 1))))
    ;; Left and right slightly angled reflector walls: 2 x 2 quads each = 16 triangles.
    (let
      [wz : i64 0]
      (while (< wz 2)
        (let
          [z0 : f32 (+ (cast -2.5 : f32) (* (cast wz : f32) (cast 4.0 : f32)))]
          [z1 : f32 (+ z0 (cast 4.0 : f32))]
          [lx0 : f32
            (+ (cast -4.5 : f32) (* (cast wz : f32) (cast 0.25 : f32)))]
          [lx1 : f32 (+ lx0 (cast 0.25 : f32))]
          [rx0 : f32 (- (cast 4.5 : f32) (* (cast wz : f32) (cast 0.25 : f32)))]
          [rx1 : f32 (- rx0 (cast 0.25 : f32))]
          [wy : i64 0]
          (while (< wy 2)
            (let
              [y0 : f32
                (+ (cast -2.25 : f32) (* (cast wy : f32) (cast 3.0 : f32)))]
              [y1 : f32 (+ y0 (cast 3.0 : f32))]
              (set!
                idx
                (rb-add-quad
                  tris
                  metas
                  idx
                  tri-count
                  lx0
                  y0
                  z0
                  lx1
                  y0
                  z1
                  lx1
                  y1
                  z1
                  lx0
                  y1
                  z0))
              (set!
                idx
                (rb-add-quad
                  tris
                  metas
                  idx
                  tri-count
                  rx0
                  y0
                  z0
                  rx0
                  y1
                  z0
                  rx1
                  y1
                  z1
                  rx1
                  y0
                  z1)))
            (set! wy (+ wy 1))))
        (set! wz (+ wz 1))))
    ;; Remaining triangles: skewed 8-triangle octahedra with round-dependent motion.
    (let
      [rng : u64 0x243f6a8885a308d3]
      [oct : i64 0]
      (while (< idx tri-count)
        (let
          [r1 : u64 (rb-splitmix rng)]
          [r2 : u64 (rb-splitmix r1)]
          [r3 : u64 (rb-splitmix r2)]
          [r4 : u64 (rb-splitmix r3)]
          [r5 : u64 (rb-splitmix r4)]
          [r6 : u64 (rb-splitmix r5)]
          [r7 : u64 (rb-splitmix r6)]
          [r8 : u64 (rb-splitmix r7)]
          [r9 : u64 (rb-splitmix r8)]
          [cx0 : f32 (* (rb-rng-signed r1) (cast 3.0 : f32))]
          [cy0 : f32
            (+ (* (rb-rng-signed r2) (cast 1.75 : f32)) (cast 0.5 : f32))]
          [cz0 : f32
            (+ (* (rb-rng-signed r3) (cast 2.5 : f32)) (cast 1.5 : f32))]
          [rx : f32 (+ (cast 0.25 : f32) (* (rb-rng-unit r4) (cast 0.5 : f32)))]
          [ry : f32 (+ (cast 0.25 : f32) (* (rb-rng-unit r5) (cast 0.5 : f32)))]
          [rz : f32 (+ (cast 0.25 : f32) (* (rb-rng-unit r6) (cast 0.5 : f32)))]
          [skx : f32 (* (rb-rng-signed r7) (cast 0.125 : f32))]
          [sky : f32 (* (rb-rng-signed r8) (cast 0.125 : f32))]
          [skz : f32 (* (rb-rng-signed r9) (cast 0.125 : f32))]
          [ph1 : i64 (bit-and (+ (* round 3) oct) 15)]
          [tw1 : i64
            (if (< ph1 8)
              (- ph1 4)
              (- 12 ph1))]
          [ph2 : i64 (bit-and (+ (* round 5) (* oct 3)) 15)]
          [tw2 : i64
            (if (< ph2 8)
              (- ph2 4)
              (- 12 ph2))]
          [cx : f32 (+ cx0 (* (cast tw1 : f32) (cast 0.0625 : f32)))]
          [cy : f32 (+ cy0 (* (cast tw2 : f32) (cast 0.03125 : f32)))]
          [cz : f32 cz0]
          [pxx : f32 (+ cx rx)]
          [pxy : f32 (+ cy sky)]
          [pxz : f32 cz]
          [nxx : f32 (- cx rx)]
          [nxy : f32 (- cy sky)]
          [nxz : f32 cz]
          [pyx : f32 (+ cx skx)]
          [pyy : f32 (+ cy ry)]
          [pyz : f32 (+ cz skz)]
          [nyx : f32 (- cx skx)]
          [nyy : f32 (- cy ry)]
          [nyz : f32 (- cz skz)]
          [pzx : f32 cx]
          [pzy : f32 cy]
          [pzz : f32 (+ cz rz)]
          [nzx : f32 cx]
          [nzy : f32 cy]
          [nzz : f32 (- cz rz)]
          (set! rng r9)
          (when
            (< idx tri-count)
            (rb-set-tri tris metas idx pyx pyy pyz pxx pxy pxz pzx pzy pzz)
            (set! idx (+ idx 1)))
          (when
            (< idx tri-count)
            (rb-set-tri tris metas idx pyx pyy pyz pzx pzy pzz nxx nxy nxz)
            (set! idx (+ idx 1)))
          (when
            (< idx tri-count)
            (rb-set-tri tris metas idx pyx pyy pyz nxx nxy nxz nzx nzy nzz)
            (set! idx (+ idx 1)))
          (when
            (< idx tri-count)
            (rb-set-tri tris metas idx pyx pyy pyz nzx nzy nzz pxx pxy pxz)
            (set! idx (+ idx 1)))
          (when
            (< idx tri-count)
            (rb-set-tri tris metas idx nyx nyy nyz pzx pzy pzz pxx pxy pxz)
            (set! idx (+ idx 1)))
          (when
            (< idx tri-count)
            (rb-set-tri tris metas idx nyx nyy nyz nxx nxy nxz pzx pzy pzz)
            (set! idx (+ idx 1)))
          (when
            (< idx tri-count)
            (rb-set-tri tris metas idx nyx nyy nyz nzx nzy nzz nxx nxy nxz)
            (set! idx (+ idx 1)))
          (when
            (< idx tri-count)
            (rb-set-tri tris metas idx nyx nyy nyz pxx pxy pxz nzx nzy nzz)
            (set! idx (+ idx 1))))
        (set! oct (+ oct 1))))))

(define (rb-meta-centroid [m : (& TriMeta)] [axis : i32]) : f32
  (cond
    [(= axis (cast 0 : i32)) m.cx]
    [(= axis (cast 1 : i32)) m.cy]
    [else m.cz]))

(define (rb-subdivide
  [nodes : (&mut nodes (Slice BvhNode))]
  [metas : (& metas (Slice TriMeta))]
  [tri-idx : (&mut tri-idx (Slice i32))]
  [st : (&mut st BuildState)]
  [node-idx : i32]
  [first : i32]
  [count : i32]
  [depth : i32]) : unit
  (when (> depth st.max-depth) (set! st.max-depth depth))
  (let
    [bmin-x : f32 rb-tmax]
    [bmin-y : f32 rb-tmax]
    [bmin-z : f32 rb-tmax]
    [bmax-x : f32 rb-neg-tmax]
    [bmax-y : f32 rb-neg-tmax]
    [bmax-z : f32 rb-neg-tmax]
    [cmin-x : f32 rb-tmax]
    [cmin-y : f32 rb-tmax]
    [cmin-z : f32 rb-tmax]
    [cmax-x : f32 rb-neg-tmax]
    [cmax-y : f32 rb-neg-tmax]
    [cmax-z : f32 rb-neg-tmax]
    [i : i64 (cast first : i64)]
    [end : i64 (cast (+ first count) : i64)]
    (while (< i end)
      (let
        [tid : i64 (cast (array-ref tri-idx i) : i64)]
        [m : (& metas TriMeta) (& (array-ref metas tid))]
        (set! bmin-x (rb-f32-min bmin-x m.min-x))
        (set! bmin-y (rb-f32-min bmin-y m.min-y))
        (set! bmin-z (rb-f32-min bmin-z m.min-z))
        (set! bmax-x (rb-f32-max bmax-x m.max-x))
        (set! bmax-y (rb-f32-max bmax-y m.max-y))
        (set! bmax-z (rb-f32-max bmax-z m.max-z))
        (set! cmin-x (rb-f32-min cmin-x m.cx))
        (set! cmin-y (rb-f32-min cmin-y m.cy))
        (set! cmin-z (rb-f32-min cmin-z m.cz))
        (set! cmax-x (rb-f32-max cmax-x m.cx))
        (set! cmax-y (rb-f32-max cmax-y m.cy))
        (set! cmax-z (rb-f32-max cmax-z m.cz)))
      (set! i (+ i 1)))
    (if (or (<= count (cast 2 : i32)) (>= depth (cast 24 : i32)))
      (set!
        (array-ref nodes (cast node-idx : i64))
        (BvhNode bmin-x bmin-y bmin-z bmax-x bmax-y bmax-z first count))
      (let
        [ex : f32 (- cmax-x cmin-x)]
        [ey : f32 (- cmax-y cmin-y)]
        [ez : f32 (- cmax-z cmin-z)]
        [axis : i32 (cast 0 : i32)]
        [extent : f32 ex]
        [cmin : f32 cmin-x]
        [left-count : i32 (/ count (cast 2 : i32))]
        (when
          (> ey extent)
          (set! axis (cast 1 : i32))
          (set! extent ey)
          (set! cmin cmin-y))
        (when
          (> ez extent)
          (set! axis (cast 2 : i32))
          (set! extent ez)
          (set! cmin cmin-z))
        (when
          (> extent rb-sah-eps)
          (let
            [bins : (Array SahBin 8) (make-array SahBin 8)]
            [left-area : (Array f32 7) (make-array f32 7)]
            [left-cnt : (Array i32 7) (make-array i32 7)]
            [right-area : (Array f32 7) (make-array f32 7)]
            [right-cnt : (Array i32 7) (make-array i32 7)]
            [scale : f32 (/ (cast 8.0 : f32) extent)]
            [b : i64 0]
            (while (< b 8)
              (set!
                (array-ref bins b)
                (SahBin
                  rb-tmax
                  rb-tmax
                  rb-tmax
                  rb-neg-tmax
                  rb-neg-tmax
                  rb-neg-tmax
                  (cast 0 : i32)))
              (set! b (+ b 1)))
            (set! i (cast first : i64))
            (while (< i end)
              (let
                [tid : i64 (cast (array-ref tri-idx i) : i64)]
                [m : (& metas TriMeta) (& (array-ref metas tid))]
                [c : f32 (rb-meta-centroid m axis)]
                [bi : i32 (cast (* (- c cmin) scale) : i32)]
                (when (< bi (cast 0 : i32)) (set! bi (cast 0 : i32)))
                (when (> bi (cast 7 : i32)) (set! bi (cast 7 : i32)))
                (let
                  [bk : i64 (cast bi : i64)]
                  [cur : SahBin (array-ref bins bk)]
                  (set!
                    (array-ref bins bk)
                    (SahBin
                      (rb-f32-min cur.min-x m.min-x)
                      (rb-f32-min cur.min-y m.min-y)
                      (rb-f32-min cur.min-z m.min-z)
                      (rb-f32-max cur.max-x m.max-x)
                      (rb-f32-max cur.max-y m.max-y)
                      (rb-f32-max cur.max-z m.max-z)
                      (+ cur.count (cast 1 : i32))))))
              (set! i (+ i 1)))
            (let
              [lmin-x : f32 rb-tmax]
              [lmin-y : f32 rb-tmax]
              [lmin-z : f32 rb-tmax]
              [lmax-x : f32 rb-neg-tmax]
              [lmax-y : f32 rb-neg-tmax]
              [lmax-z : f32 rb-neg-tmax]
              [lsum : i32 (cast 0 : i32)]
              [rmin-x : f32 rb-tmax]
              [rmin-y : f32 rb-tmax]
              [rmin-z : f32 rb-tmax]
              [rmax-x : f32 rb-neg-tmax]
              [rmax-y : f32 rb-neg-tmax]
              [rmax-z : f32 rb-neg-tmax]
              [rsum : i32 (cast 0 : i32)]
              [s : i64 0]
              (while (< s 7)
                (let
                  [lb : SahBin (array-ref bins s)]
                  (when
                    (> lb.count (cast 0 : i32))
                    (set! lmin-x (rb-f32-min lmin-x lb.min-x))
                    (set! lmin-y (rb-f32-min lmin-y lb.min-y))
                    (set! lmin-z (rb-f32-min lmin-z lb.min-z))
                    (set! lmax-x (rb-f32-max lmax-x lb.max-x))
                    (set! lmax-y (rb-f32-max lmax-y lb.max-y))
                    (set! lmax-z (rb-f32-max lmax-z lb.max-z))
                    (set! lsum (+ lsum lb.count)))
                  (set! (array-ref left-cnt s) lsum)
                  (set!
                    (array-ref left-area s)
                    (if (> lsum (cast 0 : i32))
                      (rb-half-area lmin-x lmin-y lmin-z lmax-x lmax-y lmax-z)
                      (cast 0.0 : f32))))
                (let
                  [rs : i64 (- 6 s)]
                  [rb : SahBin (array-ref bins (+ rs 1))]
                  (when
                    (> rb.count (cast 0 : i32))
                    (set! rmin-x (rb-f32-min rmin-x rb.min-x))
                    (set! rmin-y (rb-f32-min rmin-y rb.min-y))
                    (set! rmin-z (rb-f32-min rmin-z rb.min-z))
                    (set! rmax-x (rb-f32-max rmax-x rb.max-x))
                    (set! rmax-y (rb-f32-max rmax-y rb.max-y))
                    (set! rmax-z (rb-f32-max rmax-z rb.max-z))
                    (set! rsum (+ rsum rb.count)))
                  (set! (array-ref right-cnt rs) rsum)
                  (set!
                    (array-ref right-area rs)
                    (if (> rsum (cast 0 : i32))
                      (rb-half-area rmin-x rmin-y rmin-z rmax-x rmax-y rmax-z)
                      (cast 0.0 : f32))))
                (set! s (+ s 1)))
              (let
                [best-split : i32 (cast -1 : i32)]
                [best-cost : f32 rb-tmax]
                [p : i64 0]
                (while (< p 7)
                  (let
                    [lc : i32 (array-ref left-cnt p)]
                    [rc : i32 (array-ref right-cnt p)]
                    (when
                      (and (> lc (cast 0 : i32)) (> rc (cast 0 : i32)))
                      (let
                        [cost : f32
                          (+
                            (* (cast lc : f32) (array-ref left-area p))
                            (* (cast rc : f32) (array-ref right-area p)))]
                        (when
                          (< cost best-cost)
                          (set! best-cost cost)
                          (set! best-split (cast p : i32))))))
                  (set! p (+ p 1)))
                (when
                  (>= best-split (cast 0 : i32))
                  (let
                    [lo : i64 (cast first : i64)]
                    [hi : i64 (- end 1)]
                    (while (<= lo hi)
                      (let
                        [tid : i64 (cast (array-ref tri-idx lo) : i64)]
                        [m : (& metas TriMeta) (& (array-ref metas tid))]
                        [c : f32 (rb-meta-centroid m axis)]
                        [bi : i32 (cast (* (- c cmin) scale) : i32)]
                        (when (< bi (cast 0 : i32)) (set! bi (cast 0 : i32)))
                        (when (> bi (cast 7 : i32)) (set! bi (cast 7 : i32)))
                        (if (<= bi best-split)
                          (set! lo (+ lo 1))
                          (let
                            [tmp : i32 (array-ref tri-idx lo)]
                            (set! (array-ref tri-idx lo) (array-ref tri-idx hi))
                            (set! (array-ref tri-idx hi) tmp)
                            (set! hi (- hi 1))))))
                    (let
                      [part : i32 (- (cast lo : i32) first)]
                      (when
                        (and (> part (cast 0 : i32)) (< part count))
                        (set! left-count part)))))))))
        (let
          [left-idx : i32 st.node-count]
          [right-idx : i32 (+ left-idx (cast 1 : i32))]
          (set! st.node-count (+ left-idx (cast 2 : i32)))
          (set!
            (array-ref nodes (cast node-idx : i64))
            (BvhNode
              bmin-x
              bmin-y
              bmin-z
              bmax-x
              bmax-y
              bmax-z
              left-idx
              (cast 0 : i32)))
          (rb-subdivide
            nodes
            metas
            tri-idx
            st
            left-idx
            first
            left-count
            (+ depth (cast 1 : i32)))
          (rb-subdivide
            nodes
            metas
            tri-idx
            st
            right-idx
            (+ first left-count)
            (- count left-count)
            (+ depth (cast 1 : i32))))))))

(define (rb-verify-bvh
  [nodes : (& nodes (Slice BvhNode))]
  [tri-idx : (& tri-idx (Slice i32))]
  [seen : (&mut seen (Slice i32))]
  [tri-count : i64]
  [st : (& BuildState)]) : unit
  (when
    (or
      (<= st.node-count (cast 0 : i32))
      (> (cast st.node-count : i64) (* tri-count 2)))
    (io.panic "ray_bvh_trace: invalid node count"))
  (when
    (>= st.max-depth (cast 60 : i32))
    (io.panic "ray_bvh_trace: bvh depth exceeded stack limit"))
  (let
    [i : i64 0]
    (while (< i tri-count)
      (set! (array-ref seen i) (cast 0 : i32))
      (set! i (+ i 1))))
  (let
    [stack : (Array i32 64) (make-array i32 64)]
    [sp : i64 1]
    [leaf-tris : i64 0]
    (set! (array-ref stack 0) (cast 0 : i32))
    (while (> sp 0)
      (set! sp (- sp 1))
      (let
        [nidx : i64 (cast (array-ref stack sp) : i64)]
        [node : (& nodes BvhNode) (& (array-ref nodes nidx))]
        (when
          (or
            (> node.min-x node.max-x)
            (> node.min-y node.max-y)
            (> node.min-z node.max-z))
          (io.panic "ray_bvh_trace: inverted node bounds"))
        (if (> node.count (cast 0 : i32))
          (let
            [k : i64 (cast node.left-first : i64)]
            [end : i64 (+ k (cast node.count : i64))]
            (while (< k end)
              (let
                [tid : i64 (cast (array-ref tri-idx k) : i64)]
                (when
                  (or (< tid 0) (>= tid tri-count))
                  (io.panic "ray_bvh_trace: triangle index out of range"))
                (when
                  (!= (array-ref seen tid) (cast 0 : i32))
                  (io.panic "ray_bvh_trace: duplicate triangle in bvh"))
                (set! (array-ref seen tid) (cast 1 : i32))
                (set! leaf-tris (+ leaf-tris 1)))
              (set! k (+ k 1))))
          (let
            [lidx : i64 (cast node.left-first : i64)]
            [ridx : i64 (+ lidx 1)]
            (when
              (or (< lidx 0) (>= ridx (cast st.node-count : i64)))
              (io.panic "ray_bvh_trace: child index out of range"))
            (let
              [lc : (& nodes BvhNode) (& (array-ref nodes lidx))]
              [rc : (& nodes BvhNode) (& (array-ref nodes ridx))]
              (when
                (or
                  (< lc.min-x node.min-x)
                  (< lc.min-y node.min-y)
                  (< lc.min-z node.min-z)
                  (> lc.max-x node.max-x)
                  (> lc.max-y node.max-y)
                  (> lc.max-z node.max-z))
                (io.panic "ray_bvh_trace: left child exceeds parent bounds"))
              (when
                (or
                  (< rc.min-x node.min-x)
                  (< rc.min-y node.min-y)
                  (< rc.min-z node.min-z)
                  (> rc.max-x node.max-x)
                  (> rc.max-y node.max-y)
                  (> rc.max-z node.max-z))
                (io.panic "ray_bvh_trace: right child exceeds parent bounds")))
            (set! (array-ref stack sp) (cast ridx : i32))
            (set! sp (+ sp 1))
            (set! (array-ref stack sp) (cast lidx : i32))
            (set! sp (+ sp 1))))))
    (when
      (!= leaf-tris tri-count)
      (io.panic "ray_bvh_trace: missing leaf triangles")))
  (let
    [i : i64 0]
    (while (< i tri-count)
      (when
        (!= (array-ref seen i) (cast 1 : i32))
        (io.panic "ray_bvh_trace: triangle missing from bvh"))
      (set! i (+ i 1)))))

(define (rb-slab-hit
  [node : (& BvhNode)]
  [ox : f32]
  [oy : f32]
  [oz : f32]
  [inv-dx : f32]
  [inv-dy : f32]
  [inv-dz : f32]
  [best-t : f32]) : f32
  (let
    [tx1 : f32 (* (- node.min-x ox) inv-dx)]
    [tx2 : f32 (* (- node.max-x ox) inv-dx)]
    [tmin : f32 (rb-f32-min tx1 tx2)]
    [tmax : f32 (rb-f32-max tx1 tx2)]
    [ty1 : f32 (* (- node.min-y oy) inv-dy)]
    [ty2 : f32 (* (- node.max-y oy) inv-dy)]
    [tmin-y : f32 (rb-f32-max tmin (rb-f32-min ty1 ty2))]
    [tmax-y : f32 (rb-f32-min tmax (rb-f32-max ty1 ty2))]
    [tz1 : f32 (* (- node.min-z oz) inv-dz)]
    [tz2 : f32 (* (- node.max-z oz) inv-dz)]
    [tmin-z : f32 (rb-f32-max tmin-y (rb-f32-min tz1 tz2))]
    [tmax-z : f32 (rb-f32-min tmax-y (rb-f32-max tz1 tz2))]
    (if (and (>= tmax-z tmin-z) (< tmin-z best-t) (> tmax-z (cast 0.0 : f32)))
      (if (> tmin-z (cast 0.0 : f32))
        tmin-z
        (cast 0.0 : f32))
      rb-tmax)))

(define (rb-intersect-tri
  [tri : (& Tri)]
  [tri-id : i32]
  [ox : f32]
  [oy : f32]
  [oz : f32]
  [dx : f32]
  [dy : f32]
  [dz : f32]
  [hit : (&mut Hit)]) : unit
  (let
    [hx : f32 (- (* dy tri.e2z) (* dz tri.e2y))]
    [hy : f32 (- (* dz tri.e2x) (* dx tri.e2z))]
    [hz : f32 (- (* dx tri.e2y) (* dy tri.e2x))]
    [det : f32 (+ (+ (* tri.e1x hx) (* tri.e1y hy)) (* tri.e1z hz))]
    [adet : f32 (rb-f32-abs det)]
    (when
      (>= adet rb-det-eps)
      (let
        [inv-det : f32 (/ (cast 1.0 : f32) det)]
        [sx : f32 (- ox tri.v0x)]
        [sy : f32 (- oy tri.v0y)]
        [sz : f32 (- oz tri.v0z)]
        [u : f32 (* (+ (+ (* sx hx) (* sy hy)) (* sz hz)) inv-det)]
        (when
          (and (>= u (cast 0.0 : f32)) (<= u (cast 1.0 : f32)))
          (let
            [qx : f32 (- (* sy tri.e1z) (* sz tri.e1y))]
            [qy : f32 (- (* sz tri.e1x) (* sx tri.e1z))]
            [qz : f32 (- (* sx tri.e1y) (* sy tri.e1x))]
            [v : f32 (* (+ (+ (* dx qx) (* dy qy)) (* dz qz)) inv-det)]
            (when
              (and (>= v (cast 0.0 : f32)) (<= (+ u v) (cast 1.0 : f32)))
              (let
                [t : f32
                  (*
                    (+ (+ (* tri.e2x qx) (* tri.e2y qy)) (* tri.e2z qz))
                    inv-det)]
                (when
                  (and (> t rb-eps) (< t hit.t))
                  (set! hit.t t)
                  (set! hit.u u)
                  (set! hit.v v)
                  (set! hit.tri-id tri-id))))))))))

(define (rb-trace-ray
  [nodes : (& nodes (Slice BvhNode))]
  [tris : (& tris (Slice Tri))]
  [tri-idx : (& tri-idx (Slice i32))]
  [ox : f32]
  [oy : f32]
  [oz : f32]
  [dx : f32]
  [dy : f32]
  [dz : f32]
  [hit : (&mut Hit)]) : unit
  (let
    [inv-dx : f32 (rb-safe-inv dx)]
    [inv-dy : f32 (rb-safe-inv dy)]
    [inv-dz : f32 (rb-safe-inv dz)]
    (set! hit.t rb-tmax)
    (set! hit.u (cast 0.0 : f32))
    (set! hit.v (cast 0.0 : f32))
    (set! hit.tri-id (cast -1 : i32))
    (when
      (<
        (rb-slab-hit
          (& (array-ref nodes 0))
          ox
          oy
          oz
          inv-dx
          inv-dy
          inv-dz
          hit.t)
        rb-tmax)
      (let
        [stack-node : (Array i32 64) (make-array i32 64)]
        [stack-dist : (Array f32 64) (make-array f32 64)]
        [sp : i64 0]
        [curr : i64 0]
        [active : i64 1]
        (while (!= active 0)
          (let
            [node : (& nodes BvhNode) (& (array-ref nodes curr))]
            [need-pop : i64 0]
            (if (> node.count (cast 0 : i32))
              (let
                [k : i64 (cast node.left-first : i64)]
                [end : i64 (+ k (cast node.count : i64))]
                (while (< k end)
                  (let
                    [tid : i32 (array-ref tri-idx k)]
                    (rb-intersect-tri
                      (& (array-ref tris (cast tid : i64)))
                      tid
                      ox
                      oy
                      oz
                      dx
                      dy
                      dz
                      hit))
                  (set! k (+ k 1)))
                (set! need-pop 1))
              (let
                [left : i64 (cast node.left-first : i64)]
                [right : i64 (+ left 1)]
                [dist-l : f32
                  (rb-slab-hit
                    (& (array-ref nodes left))
                    ox
                    oy
                    oz
                    inv-dx
                    inv-dy
                    inv-dz
                    hit.t)]
                [dist-r : f32
                  (rb-slab-hit
                    (& (array-ref nodes right))
                    ox
                    oy
                    oz
                    inv-dx
                    inv-dy
                    inv-dz
                    hit.t)]
                (cond
                  [(and (< dist-l rb-tmax) (< dist-r rb-tmax))
                    (if (<= dist-l dist-r)
                      (begin
                        (set! (array-ref stack-node sp) (cast right : i32))
                        (set! (array-ref stack-dist sp) dist-r)
                        (set! sp (+ sp 1))
                        (set! curr left))
                      (begin
                        (set! (array-ref stack-node sp) (cast left : i32))
                        (set! (array-ref stack-dist sp) dist-l)
                        (set! sp (+ sp 1))
                        (set! curr right)))]
                  [(< dist-l rb-tmax) (set! curr left)]
                  [(< dist-r rb-tmax) (set! curr right)]
                  [else (set! need-pop 1)])))
            (when
              (!= need-pop 0)
              (let
                [found : i64 0]
                (while (and (> sp 0) (= found 0))
                  (set! sp (- sp 1))
                  (when
                    (< (array-ref stack-dist sp) hit.t)
                    (set! curr (cast (array-ref stack-node sp) : i64))
                    (set! found 1)))
                (when (= found 0) (set! active 0))))))))))

(define (rb-trace-brute
  [tris : (& tris (Slice Tri))]
  [tri-count : i64]
  [ox : f32]
  [oy : f32]
  [oz : f32]
  [dx : f32]
  [dy : f32]
  [dz : f32]
  [hit : (&mut Hit)]) : unit
  (set! hit.t rb-tmax)
  (set! hit.u (cast 0.0 : f32))
  (set! hit.v (cast 0.0 : f32))
  (set! hit.tri-id (cast -1 : i32))
  (let
    [i : i64 0]
    (while (< i tri-count)
      (rb-intersect-tri
        (& (array-ref tris i))
        (cast i : i32)
        ox
        oy
        oz
        dx
        dy
        dz
        hit)
      (set! i (+ i 1)))))

(define (rb-render-round
  [nodes : (& nodes (Slice BvhNode))]
  [tris : (& tris (Slice Tri))]
  [tri-idx : (& tri-idx (Slice i32))]
  [hit-id : (&mut hit-id (Slice i32))]
  [hit-t : (&mut hit-t (Slice f32))]
  [bounce-id : (&mut bounce-id (Slice i32))]
  [bounce-t : (&mut bounce-t (Slice f32))]
  [shade : (&mut shade (Slice f32))]
  [tri-count : i64]
  [img-size : i64]
  [round : i64]
  [node-count : i32]
  [acc : u64]) : u64
  (let
    [cam-x : f32
      (+ (cast -0.375 : f32) (* (cast (% round 7) : f32) (cast 0.125 : f32)))]
    [cam-y : f32
      (+
        (cast 0.75 : f32)
        (* (cast (% (* round 3) 5) : f32) (cast 0.0625 : f32)))]
    [cam-z : f32 (cast -7.5 : f32)]
    [cam-tilt : f32 (* (cast (- (% round 5) 2) : f32) (cast 0.03125 : f32))]
    [inv-size : f32 (/ (cast 1.0 : f32) (cast img-size : f32))]
    [prim-hit : Hit
      (Hit rb-tmax (cast 0.0 : f32) (cast 0.0 : f32) (cast -1 : i32))]
    [b-hit : Hit
      (Hit rb-tmax (cast 0.0 : f32) (cast 0.0 : f32) (cast -1 : i32))]
    [py : i64 0]
    (while (< py img-size)
      (let
        [ndc-y : f32
          (-
            (cast 1.0 : f32)
            (*
              (* (+ (cast py : f32) (cast 0.5 : f32)) inv-size)
              (cast 2.0 : f32)))]
        [dy : f32 (- (* ndc-y (cast 0.75 : f32)) (cast 0.125 : f32))]
        [row-base : i64 (* py img-size)]
        [px : i64 0]
        (while (< px img-size)
          (let
            [ndc-x : f32
              (-
                (*
                  (* (+ (cast px : f32) (cast 0.5 : f32)) inv-size)
                  (cast 2.0 : f32))
                (cast 1.0 : f32))]
            [dx : f32 (+ (* ndc-x (cast 0.75 : f32)) cam-tilt)]
            [dz : f32 (cast 1.5 : f32)]
            [pix : i64 (+ row-base px)]
            (rb-trace-ray
              nodes
              tris
              tri-idx
              cam-x
              cam-y
              cam-z
              dx
              dy
              dz
              (&mut prim-hit))
            (if (< prim-hit.tri-id (cast 0 : i32))
              (begin
                (set! (array-ref hit-id pix) (cast -1 : i32))
                (set! (array-ref hit-t pix) (cast 0.0 : f32))
                (set! (array-ref bounce-id pix) (cast -1 : i32))
                (set! (array-ref bounce-t pix) (cast 0.0 : f32))
                (set! (array-ref shade pix) (cast 0.0 : f32)))
              (let
                [tid : i64 (cast prim-hit.tri-id : i64)]
                [tri : (& tris Tri) (& (array-ref tris tid))]
                [hx : f32 (+ cam-x (* prim-hit.t dx))]
                [hy : f32 (+ cam-y (* prim-hit.t dy))]
                [hz : f32 (+ cam-z (* prim-hit.t dz))]
                [nx : f32 tri.nx]
                [ny : f32 tri.ny]
                [nz : f32 tri.nz]
                [dn : f32 (+ (+ (* dx nx) (* dy ny)) (* dz nz))]
                [n2 : f32 (+ (+ (* nx nx) (* ny ny)) (* nz nz))]
                (when
                  (> dn (cast 0.0 : f32))
                  (set! nx (neg nx))
                  (set! ny (neg ny))
                  (set! nz (neg nz))
                  (set! dn (neg dn)))
                (let
                  [r-scale : f32 (/ (* (cast 2.0 : f32) dn) n2)]
                  [rx : f32 (- dx (* r-scale nx))]
                  [ry : f32 (- dy (* r-scale ny))]
                  [rz : f32 (- dz (* r-scale nz))]
                  [max-n : f32
                    (rb-f32-max
                      (rb-f32-abs nx)
                      (rb-f32-max (rb-f32-abs ny) (rb-f32-abs nz)))]
                  [inv-max-n : f32 (/ (cast 1.0 : f32) max-n)]
                  [ox2 : f32 (+ hx (* (* nx inv-max-n) rb-bounce-bias))]
                  [oy2 : f32 (+ hy (* (* ny inv-max-n) rb-bounce-bias))]
                  [oz2 : f32 (+ hz (* (* nz inv-max-n) rb-bounce-bias))]
                  [nl : f32
                    (+
                      (+ (* nx (cast 0.5 : f32)) (* ny (cast 1.0 : f32)))
                      (* nz (cast -0.75 : f32)))]
                  [diff : f32
                    (if (> nl (cast 0.0 : f32))
                      (* (* nl inv-max-n) (cast 0.5 : f32))
                      (cast 0.0 : f32))]
                  [prim-val : f32
                    (+
                      (+ (cast 0.125 : f32) diff)
                      (* (cast 0.25 : f32) (+ prim-hit.u prim-hit.v)))]
                  (set! (array-ref hit-id pix) prim-hit.tri-id)
                  (set! (array-ref hit-t pix) prim-hit.t)
                  (rb-trace-ray
                    nodes
                    tris
                    tri-idx
                    ox2
                    oy2
                    oz2
                    rx
                    ry
                    rz
                    (&mut b-hit))
                  (if (< b-hit.tri-id (cast 0 : i32))
                    (begin
                      (set! (array-ref bounce-id pix) (cast -1 : i32))
                      (set! (array-ref bounce-t pix) (cast 0.0 : f32))
                      (set! (array-ref shade pix) prim-val))
                    (let
                      [btid : i64 (cast b-hit.tri-id : i64)]
                      [btri : (& tris Tri) (& (array-ref tris btid))]
                      [bnx : f32 btri.nx]
                      [bny : f32 btri.ny]
                      [bnz : f32 btri.nz]
                      [bdn : f32 (+ (+ (* rx bnx) (* ry bny)) (* rz bnz))]
                      (when
                        (> bdn (cast 0.0 : f32))
                        (set! bnx (neg bnx))
                        (set! bny (neg bny))
                        (set! bnz (neg bnz)))
                      (let
                        [bmax-n : f32
                          (rb-f32-max
                            (rb-f32-abs bnx)
                            (rb-f32-max (rb-f32-abs bny) (rb-f32-abs bnz)))]
                        [binv-max : f32 (/ (cast 1.0 : f32) bmax-n)]
                        [bnl : f32
                          (+
                            (+
                              (* bnx (cast 0.5 : f32))
                              (* bny (cast 1.0 : f32)))
                            (* bnz (cast -0.75 : f32)))]
                        [bdiff : f32
                          (if (> bnl (cast 0.0 : f32))
                            (* (* bnl binv-max) (cast 0.25 : f32))
                            (cast 0.0 : f32))]
                        [atten : f32
                          (/
                            (cast 1.0 : f32)
                            (+ (cast 1.0 : f32) (* (cast 0.125 : f32) b-hit.t)))]
                        (set! (array-ref bounce-id pix) b-hit.tri-id)
                        (set! (array-ref bounce-t pix) b-hit.t)
                        (set!
                          (array-ref shade pix)
                          (+ prim-val (* (+ (cast 0.125 : f32) bdiff) atten))))))))))
          (set! px (+ px 1))))
      (set! py (+ py 1)))
    ;; Verify hit/depth invariants and fold 64-bit FNV-1a checksum.
    (let
      [pixels : i64 (* img-size img-size)]
      [prim-hits : i64 0]
      [bounce-hits : i64 0]
      [min-t : f32 rb-tmax]
      [max-t : f32 (cast 0.0 : f32)]
      [p : i64 0]
      (while (< p pixels)
        (let
          [hid : i32 (array-ref hit-id p)]
          [ht : f32 (array-ref hit-t p)]
          [bid : i32 (array-ref bounce-id p)]
          [bt : f32 (array-ref bounce-t p)]
          [sh : f32 (array-ref shade p)]
          (if (= hid (cast -1 : i32))
            (when
              (or
                (!= ht (cast 0.0 : f32))
                (!= bid (cast -1 : i32))
                (!= bt (cast 0.0 : f32))
                (!= sh (cast 0.0 : f32)))
              (io.panic "ray_bvh_trace: corrupt miss pixel"))
            (begin
              (when
                (or (< hid (cast 0 : i32)) (>= (cast hid : i64) tri-count))
                (io.panic "ray_bvh_trace: primary hit id out of range"))
              (when
                (or
                  (not (> ht (cast 2.0 : f32)))
                  (not (< ht (cast 16.0 : f32))))
                (io.panic "ray_bvh_trace: primary depth out of bounds"))
              (when
                (not (>= sh (cast 0.125 : f32)))
                (io.panic "ray_bvh_trace: primary shade below ambient floor"))
              (set! prim-hits (+ prim-hits 1))
              (set! min-t (rb-f32-min min-t ht))
              (set! max-t (rb-f32-max max-t ht))
              (if (= bid (cast -1 : i32))
                (when
                  (!= bt (cast 0.0 : f32))
                  (io.panic "ray_bvh_trace: corrupt bounce miss depth"))
                (begin
                  (when
                    (or (< bid (cast 0 : i32)) (>= (cast bid : i64) tri-count))
                    (io.panic "ray_bvh_trace: bounce hit id out of range"))
                  (when
                    (or (not (> bt rb-eps)) (not (< bt (cast 32.0 : f32))))
                    (io.panic "ray_bvh_trace: bounce depth out of bounds"))
                  (set! bounce-hits (+ bounce-hits 1)))))))
        (set! p (+ p 1)))
      (when
        (or (<= prim-hits (/ pixels 4)) (>= prim-hits pixels))
        (io.panic "ray_bvh_trace: primary hit coverage out of range"))
      (when
        (<= bounce-hits (/ prim-hits 8))
        (io.panic "ray_bvh_trace: bounce hit coverage too low"))
      (when
        (not (< min-t max-t))
        (io.panic "ray_bvh_trace: degenerate depth spread"))
      ;; Spot-check 64 primary rays against brute-force Moller-Trumbore oracle.
      (let
        [stride : i64 (/ pixels 64)]
        [step : i64
          (if (< stride 1)
            1
            stride)]
        [sample-p : i64 (% (* round 17) step)]
        [brute : Hit
          (Hit rb-tmax (cast 0.0 : f32) (cast 0.0 : f32) (cast -1 : i32))]
        (while (< sample-p pixels)
          (let
            [sy : i64 (/ sample-p img-size)]
            [sx : i64 (% sample-p img-size)]
            [ndc-y : f32
              (-
                (cast 1.0 : f32)
                (*
                  (* (+ (cast sy : f32) (cast 0.5 : f32)) inv-size)
                  (cast 2.0 : f32)))]
            [ndc-x : f32
              (-
                (*
                  (* (+ (cast sx : f32) (cast 0.5 : f32)) inv-size)
                  (cast 2.0 : f32))
                (cast 1.0 : f32))]
            [dx : f32 (+ (* ndc-x (cast 0.75 : f32)) cam-tilt)]
            [dy : f32 (- (* ndc-y (cast 0.75 : f32)) (cast 0.125 : f32))]
            [dz : f32 (cast 1.5 : f32)]
            [got-id : i32 (array-ref hit-id sample-p)]
            [got-t : f32 (array-ref hit-t sample-p)]
            (rb-trace-brute
              tris
              tri-count
              cam-x
              cam-y
              cam-z
              dx
              dy
              dz
              (&mut brute))
            (if (< brute.tri-id (cast 0 : i32))
              (when
                (>= got-id (cast 0 : i32))
                (io.panic "ray_bvh_trace: bvh false hit vs brute force"))
              (begin
                (when
                  (< got-id (cast 0 : i32))
                  (io.panic "ray_bvh_trace: bvh missed hit vs brute force"))
                (when
                  (> (rb-f32-abs (- brute.t got-t)) rb-bounce-bias)
                  (io.panic "ray_bvh_trace: bvh depth mismatch vs brute force")))))
          (set! sample-p (+ sample-p step))))
      (let
        [h : u64 acc]
        (set! h (rb-mix h (cast node-count : u64)))
        (set! h (rb-mix h (cast prim-hits : u64)))
        (set! h (rb-mix h (cast bounce-hits : u64)))
        (set! p 0)
        (while (< p pixels)
          (set!
            h
            (rb-mix
              h
              (cast (cast (+ (array-ref hit-id p) (cast 1 : i32)) : u32) : u64)))
          (set!
            h
            (rb-mix h (cast (math.f32-to-bits (array-ref hit-t p)) : u64)))
          (set!
            h
            (rb-mix
              h
              (cast
                (cast (+ (array-ref bounce-id p) (cast 1 : i32)) : u32)
                : u64)))
          (set!
            h
            (rb-mix h (cast (math.f32-to-bits (array-ref bounce-t p)) : u64)))
          (set!
            h
            (rb-mix h (cast (math.f32-to-bits (array-ref shade p)) : u64)))
          (set! p (+ p 1)))
        h))))

(define (rb-bench [tri-count : i64] [img-size : i64] [rounds : i64]) : u64
  (when
    (or (< tri-count 128) (< img-size 16) (< rounds 1))
    (io.panic "ray_bvh_trace: invalid arguments"))
  (let
    [pixels : i64 (* img-size img-size)]
    [max-nodes : i64 (* tri-count 2)]
    [tris : trivec.Vec (rb-zero-tris tri-count)]
    [metas : metavec.Vec (rb-zero-metas tri-count)]
    [nodes : nodevec.Vec (rb-zero-nodes max-nodes)]
    [tri-idx : i32vec.Vec (rb-zero-i32-vec tri-count)]
    [seen : i32vec.Vec (rb-zero-i32-vec tri-count)]
    [hit-id : i32vec.Vec (rb-zero-i32-vec pixels)]
    [hit-t : f32vec.Vec (rb-zero-f32-vec pixels)]
    [bounce-id : i32vec.Vec (rb-zero-i32-vec pixels)]
    [bounce-t : f32vec.Vec (rb-zero-f32-vec pixels)]
    [shade : f32vec.Vec (rb-zero-f32-vec pixels)]
    [acc : u64 rb-hash-basis]
    [round : i64 0]
    (while (< round rounds)
      (rb-build-scene
        (trivec.view-mut (&mut tris))
        (metavec.view-mut (&mut metas))
        tri-count
        round)
      (let
        [tidx-view (i32vec.view-mut (&mut tri-idx))]
        [i : i64 0]
        (while (< i tri-count)
          (set! (array-ref tidx-view i) (cast i : i32))
          (set! i (+ i 1))))
      (let
        [st : BuildState (BuildState (cast 1 : i32) (cast 0 : i32))]
        (rb-subdivide
          (nodevec.view-mut (&mut nodes))
          (metavec.view (& metas))
          (i32vec.view-mut (&mut tri-idx))
          (&mut st)
          (cast 0 : i32)
          (cast 0 : i32)
          (cast tri-count : i32)
          (cast 0 : i32))
        (rb-verify-bvh
          (nodevec.view (& nodes))
          (i32vec.view (& tri-idx))
          (i32vec.view-mut (&mut seen))
          tri-count
          (& st))
        (set!
          acc
          (rb-render-round
            (nodevec.view (& nodes))
            (trivec.view (& tris))
            (i32vec.view (& tri-idx))
            (i32vec.view-mut (&mut hit-id))
            (f32vec.view-mut (&mut hit-t))
            (i32vec.view-mut (&mut bounce-id))
            (f32vec.view-mut (&mut bounce-t))
            (f32vec.view-mut (&mut shade))
            tri-count
            img-size
            round
            st.node-count
            acc)))
      (set! round (+ round 1)))
    acc))

(define (main) : i64
  (let
    [tri-count : i64 (string.>int (io.arg 1))]
    [img-size : i64 (string.>int (io.arg 2))]
    [rounds : i64 (string.>int (io.arg 3))]
    (io.println "{}" (rb-bench tri-count img-size rounds))
    0))