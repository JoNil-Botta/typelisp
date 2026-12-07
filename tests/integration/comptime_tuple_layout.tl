;; `size-of` and `align-of` on a bare tuple type lay the tuple out exactly as
;; the backend does: each element at its aligned offset, the total rounded up
;; to the widest element alignment. A tuple field occupies `size-of` bytes at
;; its `offset-of`, and both agree with the field addresses of a runtime
;; value. Refs #10952.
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

(define (main) : i64
  (let
    [wide : Wide (Wide (tuple 1 2 3) 4)]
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
    ;; Exit 0 when the tuple occupies its size in Wide (#10952 exited 16).
    (-
      (comptime (size-of (type Wide)))
      (+
        (comptime (size-of (type (Tuple i64 i64 i64))))
        (comptime (offset-of (type Wide) t))
        8))))