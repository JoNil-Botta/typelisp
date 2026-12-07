;; `size-of` and `align-of` on a bare tuple type lay the tuple out exactly as
;; the backend does: each element at its aligned offset, the total rounded up
;; to the widest element alignment. A tuple field occupies `size-of` bytes at
;; its `offset-of`, and both agree with the field addresses of a runtime
;; value. Refs #10952.
(import stdlib.comptime)
(import stdlib.io)
(import stdlib.string)

(defstruct Small
  (a u16)
  (b u8))

;; The #10952 reproducer: the tuple field occupies 24 bytes.
(defstruct Wide
  (t (Tuple i64 i64 i64))
  (z i64))

(defstruct Bytes2
  (pre u8)
  (t (Tuple u8 u8))
  (post u8))

(defstruct Mixed
  (pre u8)
  (t (Tuple u8 i64))
  (post u8))

(defstruct Narrow
  (pre u8)
  (t (Tuple i32 u8))
  (post u8))

(defstruct Nested
  (pre u8)
  (t (Tuple (Tuple u8 i16) u8))
  (post u8))

(defstruct Deep
  (pre u8)
  (t (Tuple u8 (Tuple i32 u8) (Array u16 3)))
  (post u8))

(defstruct Named
  (pre u8)
  (t (Tuple u8 Small))
  (post u8))

(defstruct Boxed
  (pre u8)
  (t (Tuple bool (Box i64)))
  (post u8))

;; The runtime offsets of a holder value's `t` and `post` fields.
(defmacro (runtime-offsets [holder : Expr] [t-field : Expr] [post-field : Expr]) : Expr
  `(let
    [base : i64
      (unsafe
        (cast (ptr->int (ptr-cast (ptr-addr-of ,holder) : (Ptr u8))) : i64))]
    [t : i64
      (unsafe
        (cast (ptr->int (ptr-cast (ptr-addr-of ,t-field) : (Ptr u8))) : i64))]
    [post : i64
      (unsafe
        (cast (ptr->int (ptr-cast (ptr-addr-of ,post-field) : (Ptr u8))) : i64))]
    (tuple (- t base) (- post base))))

;; Print the tuple's size and alignment, then whether the comptime layout of
;; the holder field matches both the tuple's own layout and the runtime value.
(defmacro (report
  [name : Expr]
  [holder-type : Expr]
  [tuple-type : Expr]
  [holder : Expr]
  [t-field : Expr]
  [post-field : Expr]) : Expr
  `(let
    [size : i64 (comptime (size-of (type ,tuple-type)))]
    [align : i64 (comptime (align-of (type ,tuple-type)))]
    [t-offset : i64 (comptime (offset-of (type ,holder-type) t))]
    [post-offset : i64 (comptime (offset-of (type ,holder-type) post))]
    [offsets : (Tuple i64 i64) (runtime-offsets ,holder ,t-field ,post-field)]
    [consistent : bool
      (and
        (= (% t-offset align) 0)
        (= post-offset (+ t-offset size))
        (= (comptime (align-of (type ,holder-type))) align)
        (=
          (comptime (size-of (type ,holder-type)))
          (* (/ (+ post-offset align) align) align))
        (= (tuple-ref offsets 0) t-offset)
        (= (tuple-ref offsets 1) post-offset))]
    (io.print-format
      "{} {} {} {}\n"
      ,name
      (string.int->string size)
      (string.int->string align)
      (if consistent
        "ok"
        "MISMATCH"))))

;; The size and alignment of a value's type, through `expr-type`.
(defmacro (value-size [value : Expr]) : Expr
  (let
    [ty : Expr (comptime.expr-type value)]
    `(comptime (size-of (type ,ty)))))

(defmacro (value-align [value : Expr]) : Expr
  (let
    [ty : Expr (comptime.expr-type value)]
    `(comptime (align-of (type ,ty)))))

(define (main) : i64
  (let
    [bytes2 : Bytes2 (Bytes2 1 (tuple 2 3) 4)]
    [mixed : Mixed (Mixed 1 (tuple 2 3) 4)]
    [narrow : Narrow (Narrow 1 (tuple 2 3) 4)]
    [nested : Nested (Nested 1 (tuple (tuple 2 3) 4) 5)]
    [deep : Deep (Deep 1 (tuple 2 (tuple 3 4) (array 5 6 7)) 8)]
    [named : Named (Named 1 (tuple 2 (Small 3 4)) 5)]
    [boxed : Boxed (Boxed 1 (tuple true (box 2)) 3)]
    (report "u8,u8" Bytes2 (Tuple u8 u8) bytes2 bytes2.t bytes2.post)
    (report "u8,i64" Mixed (Tuple u8 i64) mixed mixed.t mixed.post)
    (report "i32,u8" Narrow (Tuple i32 u8) narrow narrow.t narrow.post)
    (report
      "(u8,i16),u8"
      Nested
      (Tuple (Tuple u8 i16) u8)
      nested
      nested.t
      nested.post)
    (report
      "u8,(i32,u8),[u16;3]"
      Deep
      (Tuple u8 (Tuple i32 u8) (Array u16 3))
      deep
      deep.t
      deep.post)
    (report "u8,Small" Named (Tuple u8 Small) named named.t named.post)
    (report "bool,Box" Boxed (Tuple bool (Box i64)) boxed boxed.t boxed.post)
    ;; Each nested tuple is laid out once per query, so a deep chain and the
    ;; #9582 DAG `x_i = (tuple x_{i-1} x_{i-1})` finish at once.
    (let
      [b : u8 1]
      [y0 : i64 0]
      [y1 (tuple b y0)]
      [y2 (tuple b y1)]
      [y3 (tuple b y2)]
      [y4 (tuple b y3)]
      [y5 (tuple b y4)]
      [y6 (tuple b y5)]
      [y7 (tuple b y6)]
      [y8 (tuple b y7)]
      [y9 (tuple b y8)]
      [y10 (tuple b y9)]
      [y11 (tuple b y10)]
      [y12 (tuple b y11)]
      [y13 (tuple b y12)]
      [y14 (tuple b y13)]
      [y15 (tuple b y14)]
      [y16 (tuple b y15)]
      [y17 (tuple b y16)]
      [y18 (tuple b y17)]
      [y19 (tuple b y18)]
      [y20 (tuple b y19)]
      [y21 (tuple b y20)]
      [y22 (tuple b y21)]
      [y23 (tuple b y22)]
      [y24 (tuple b y23)]
      [y25 (tuple b y24)]
      [y26 (tuple b y25)]
      [y27 (tuple b y26)]
      [y28 (tuple b y27)]
      [y29 (tuple b y28)]
      [y30 (tuple b y29)]
      (io.print-format
        "chain30 {} {}\n"
        (string.int->string (value-size y30))
        (string.int->string (value-align y30))))
    (let
      [x0 : u8 0]
      [x1 (tuple x0 x0)]
      [x2 (tuple x1 x1)]
      [x3 (tuple x2 x2)]
      [x4 (tuple x3 x3)]
      [x5 (tuple x4 x4)]
      [x6 (tuple x5 x5)]
      [x7 (tuple x6 x6)]
      [x8 (tuple x7 x7)]
      [x9 (tuple x8 x8)]
      [x10 (tuple x9 x9)]
      [x11 (tuple x10 x10)]
      [x12 (tuple x11 x11)]
      [x13 (tuple x12 x12)]
      [x14 (tuple x13 x13)]
      (io.print-format "dag14 {}\n" (string.int->string (value-size x14))))
    ;; Exit 0 when the tuple occupies its size in Wide (#10952 exited 16).
    (-
      (comptime (size-of (type Wide)))
      (+
        (comptime (size-of (type (Tuple i64 i64 i64))))
        (comptime (offset-of (type Wide) t))
        8))))