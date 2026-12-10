; CTFE integer semantics match runtime for every width (#10921, #10941).
; Each case folds an expression with `(comptime ...)` and evaluates the same
; expression at runtime; any disagreement prints the case and fails the exit.
(import stdlib.comptime)
(import stdlib.io)

(defmacro (agree [label : Expr] [e : Expr]) : Expr
  `(if (= (comptime (cast ,e : i64)) (cast ,e : i64))
    0
    (begin
      (io.println ,label)
      1)))

(defmacro (agree-bool [label : Expr] [e : Expr]) : Expr
  `(if (=
    (comptime
      (if ,e
        1
        0))
    (if ,e
      1
      0))
    0
    (begin
      (io.println ,label)
      1)))

;; #10921: narrow arithmetic in a macro body wraps like runtime.
(defmacro (narrow-wrap) : Expr
  (let
    [a : i8 (cast 127 : i8)]
    [b : i8 (cast 1 : i8)]
    (comptime.expr-int (cast (+ a b) : i64))))

;; #10941: u64 division, ordering and shr in a macro body are unsigned.
(defmacro (u64-unsigned) : Expr
  (let
    [big : u64 (ann 18446744073709551615 : u64)]
    [one : u64 (ann 1 : u64)]
    (comptime.expr-int
      (+
        (if (< one big)
          1
          0)
        (if (= (/ one big) (ann 0 : u64))
          2
          0)
        (if (= (shr big one) (ann 9223372036854775807 : u64))
          4
          0)
        (if (= (/ (ann 9223372036854775808 : u64) big) (ann 0 : u64))
          8
          0)
        (if (=
          (% (ann 9223372036854775808 : u64) big)
          (ann 9223372036854775808 : u64))
          16
          0)))))

;; A builtin's i64 parameter types its argument's literals as i64.
(defmacro (builtin-shift-arg) : Expr
  (comptime.expr-int (shl 1 40)))

(defmacro (builtin-mul-arg) : Expr
  (comptime.expr-int (* 1000000 1000000)))

;; An index parameter is i64 too: (shr (shl 1 40) 39) is 2.
(defmacro (builtin-index-arg) : Expr
  (comptime.expr-list-nth
    (comptime.expr-list-cons
      (comptime.expr-int 5)
      (comptime.expr-list-cons
        (comptime.expr-int 6)
        (comptime.expr-list-cons
          (comptime.expr-int 7)
          (comptime.expr-list-empty))))
    (shr (shl 1 40) 39)))

;; A macro body reads operands from let, match and if tails.
(defmacro (macro-tails) : Expr
  (let
    [m : u8
      (match (ann 0 : u8)
        [x (- x (ann 1 : u8))])]
    [t : u64
      (if true
        (ann 18446744073709551615 : u64)
        (ann 0 : u64))]
    (comptime.expr-int
      (+
        (cast m : i64)
        (if (>
          t
          (let
            [one : u64 (ann 1 : u64)]
            one))
          1000
          0)))))

;; Without a context, an `if` branch or `match` arm has the integer type its
;; siblings state, read before the taken one is evaluated, as the checker
;; checks a literal branch at the other branch's type.
(defmacro (sibling-if-u8) : Expr
  (let
    [x : u8 (ann 200 : u8)]
    (comptime.expr-int
      (cast
        (+
          (if true
            200
            (+ x 0))
          100)
        : i64))))

(defmacro (sibling-if-i8-shl) : Expr
  (let
    [y : i8 (ann 5 : i8)]
    (comptime.expr-int
      (cast
        (shl
          (if true
            1
            (+ y 0))
          7)
        : i64))))

(defmacro (sibling-match-u8) : Expr
  (let
    [x : u8 (ann 200 : u8)]
    (comptime.expr-int
      (cast
        (match 0
          [0 (/ (+ 200 100) 3)]
          [_ x])
        : i64))))

(define (main) : i64
  (let
    [mismatches : i64
      (+
        (agree "i8 max+1" (+ (ann 127 : i8) (ann 1 : i8)))
        (agree "i8 max+literal" (+ (ann 127 : i8) 1))
        (agree "i8 min-1" (- (ann -128 : i8) (ann 1 : i8)))
        (agree "i8 max*2" (* (ann 127 : i8) (ann 2 : i8)))
        (agree "i8 max*max" (* (ann 127 : i8) (ann 127 : i8)))
        (agree "i8 neg min" (neg (ann -128 : i8)))
        (agree "i8 bit-not 0" (bit-not (ann 0 : i8)))
        (agree "i8 max/3" (/ (ann 127 : i8) (ann 3 : i8)))
        (agree "i8 max%7" (% (ann 127 : i8) (ann 7 : i8)))
        (agree "i8 max/max" (/ (ann 127 : i8) (ann 127 : i8)))
        (agree "i8 1/max" (/ (ann 1 : i8) (ann 127 : i8)))
        (agree "i8 min/7" (/ (ann -128 : i8) (ann 7 : i8)))
        (agree "i8 min%7" (% (ann -128 : i8) (ann 7 : i8)))
        (agree "i8 min/1" (/ (ann -128 : i8) (ann 1 : i8)))
        (agree-bool "i8 min<max" (< (ann -128 : i8) (ann 127 : i8)))
        (agree-bool "i8 1<max" (< (ann 1 : i8) (ann 127 : i8)))
        (agree-bool "i8 max<=1" (<= (ann 127 : i8) (ann 1 : i8)))
        (agree-bool "i8 max>1" (> (ann 127 : i8) (ann 1 : i8)))
        (agree-bool "i8 1>=max" (>= (ann 1 : i8) (ann 127 : i8)))
        (agree-bool
          "i8 max+1<max"
          (< (+ (ann 127 : i8) (ann 1 : i8)) (ann 127 : i8)))
        (agree "i8 shl 1 w-1" (shl (ann 1 : i8) 7))
        (agree "i8 shl max 1" (shl (ann 127 : i8) 1))
        (agree "i8 shr max 1" (shr (ann 127 : i8) 1))
        (agree "i8 shr max w-1" (shr (ann 127 : i8) 7))
        (agree "i8 shr (max+1) 1" (shr (+ (ann 127 : i8) (ann 1 : i8)) 1))
        (agree "i8 shr min 1" (shr (ann -128 : i8) 1))
        (agree
          "i8 bit-and/or/xor"
          (bit-xor
            (bit-or (ann 127 : i8) (ann 1 : i8))
            (bit-and (ann -128 : i8) (ann 127 : i8))))
        (agree "i8 cast to i8" (cast (+ (ann 127 : i8) (ann 1 : i8)) : i8))
        (agree "i8 cast to u16" (cast (- (ann -128 : i8) (ann 1 : i8)) : u16))
        (agree
          "i8 typed let wrap"
          (let
            [x : i8 (+ 127 1)]
            x))
        (agree "i8 ann wrap" (ann (+ 127 1) : i8))
        (agree "u8 max+1" (+ (ann 255 : u8) (ann 1 : u8)))
        (agree "u8 max+literal" (+ (ann 255 : u8) 1))
        (agree "u8 min-1" (- (ann 0 : u8) (ann 1 : u8)))
        (agree "u8 max*2" (* (ann 255 : u8) (ann 2 : u8)))
        (agree "u8 max*max" (* (ann 255 : u8) (ann 255 : u8)))
        (agree "u8 neg 1" (neg (ann 1 : u8)))
        (agree "u8 bit-not 0" (bit-not (ann 0 : u8)))
        (agree "u8 max/3" (/ (ann 255 : u8) (ann 3 : u8)))
        (agree "u8 max%7" (% (ann 255 : u8) (ann 7 : u8)))
        (agree "u8 max/max" (/ (ann 255 : u8) (ann 255 : u8)))
        (agree "u8 1/max" (/ (ann 1 : u8) (ann 255 : u8)))
        (agree-bool "u8 min<max" (< (ann 0 : u8) (ann 255 : u8)))
        (agree-bool "u8 1<max" (< (ann 1 : u8) (ann 255 : u8)))
        (agree-bool "u8 max<=1" (<= (ann 255 : u8) (ann 1 : u8)))
        (agree-bool "u8 max>1" (> (ann 255 : u8) (ann 1 : u8)))
        (agree-bool "u8 1>=max" (>= (ann 1 : u8) (ann 255 : u8)))
        (agree-bool
          "u8 max+1<max"
          (< (+ (ann 255 : u8) (ann 1 : u8)) (ann 255 : u8)))
        (agree "u8 shl 1 w-1" (shl (ann 1 : u8) 7))
        (agree "u8 shl max 1" (shl (ann 255 : u8) 1))
        (agree "u8 shr max 1" (shr (ann 255 : u8) 1))
        (agree "u8 shr max w-1" (shr (ann 255 : u8) 7))
        (agree "u8 shr (max+1) 1" (shr (+ (ann 255 : u8) (ann 1 : u8)) 1))
        (agree
          "u8 bit-and/or/xor"
          (bit-xor
            (bit-or (ann 255 : u8) (ann 1 : u8))
            (bit-and (ann 0 : u8) (ann 255 : u8))))
        (agree "u8 cast to i8" (cast (+ (ann 255 : u8) (ann 1 : u8)) : i8))
        (agree "u8 cast to u16" (cast (- (ann 0 : u8) (ann 1 : u8)) : u16))
        (agree
          "u8 typed let wrap"
          (let
            [x : u8 (+ 255 1)]
            x))
        (agree "u8 ann wrap" (ann (+ 255 1) : u8))
        (agree "i16 max+1" (+ (ann 32767 : i16) (ann 1 : i16)))
        (agree "i16 max+literal" (+ (ann 32767 : i16) 1))
        (agree "i16 min-1" (- (ann -32768 : i16) (ann 1 : i16)))
        (agree "i16 max*2" (* (ann 32767 : i16) (ann 2 : i16)))
        (agree "i16 max*max" (* (ann 32767 : i16) (ann 32767 : i16)))
        (agree "i16 neg min" (neg (ann -32768 : i16)))
        (agree "i16 bit-not 0" (bit-not (ann 0 : i16)))
        (agree "i16 max/3" (/ (ann 32767 : i16) (ann 3 : i16)))
        (agree "i16 max%7" (% (ann 32767 : i16) (ann 7 : i16)))
        (agree "i16 max/max" (/ (ann 32767 : i16) (ann 32767 : i16)))
        (agree "i16 1/max" (/ (ann 1 : i16) (ann 32767 : i16)))
        (agree "i16 min/7" (/ (ann -32768 : i16) (ann 7 : i16)))
        (agree "i16 min%7" (% (ann -32768 : i16) (ann 7 : i16)))
        (agree "i16 min/1" (/ (ann -32768 : i16) (ann 1 : i16)))
        (agree-bool "i16 min<max" (< (ann -32768 : i16) (ann 32767 : i16)))
        (agree-bool "i16 1<max" (< (ann 1 : i16) (ann 32767 : i16)))
        (agree-bool "i16 max<=1" (<= (ann 32767 : i16) (ann 1 : i16)))
        (agree-bool "i16 max>1" (> (ann 32767 : i16) (ann 1 : i16)))
        (agree-bool "i16 1>=max" (>= (ann 1 : i16) (ann 32767 : i16)))
        (agree-bool
          "i16 max+1<max"
          (< (+ (ann 32767 : i16) (ann 1 : i16)) (ann 32767 : i16)))
        (agree "i16 shl 1 w-1" (shl (ann 1 : i16) 15))
        (agree "i16 shl max 1" (shl (ann 32767 : i16) 1))
        (agree "i16 shr max 1" (shr (ann 32767 : i16) 1))
        (agree "i16 shr max w-1" (shr (ann 32767 : i16) 15))
        (agree "i16 shr (max+1) 1" (shr (+ (ann 32767 : i16) (ann 1 : i16)) 1))
        (agree "i16 shr min 1" (shr (ann -32768 : i16) 1))
        (agree
          "i16 bit-and/or/xor"
          (bit-xor
            (bit-or (ann 32767 : i16) (ann 1 : i16))
            (bit-and (ann -32768 : i16) (ann 32767 : i16))))
        (agree "i16 cast to i8" (cast (+ (ann 32767 : i16) (ann 1 : i16)) : i8))
        (agree
          "i16 cast to u16"
          (cast (- (ann -32768 : i16) (ann 1 : i16)) : u16))
        (agree
          "i16 typed let wrap"
          (let
            [x : i16 (+ 32767 1)]
            x))
        (agree "i16 ann wrap" (ann (+ 32767 1) : i16))
        (agree "u16 max+1" (+ (ann 65535 : u16) (ann 1 : u16)))
        (agree "u16 max+literal" (+ (ann 65535 : u16) 1))
        (agree "u16 min-1" (- (ann 0 : u16) (ann 1 : u16)))
        (agree "u16 max*2" (* (ann 65535 : u16) (ann 2 : u16)))
        (agree "u16 max*max" (* (ann 65535 : u16) (ann 65535 : u16)))
        (agree "u16 neg 1" (neg (ann 1 : u16)))
        (agree "u16 bit-not 0" (bit-not (ann 0 : u16)))
        (agree "u16 max/3" (/ (ann 65535 : u16) (ann 3 : u16)))
        (agree "u16 max%7" (% (ann 65535 : u16) (ann 7 : u16)))
        (agree "u16 max/max" (/ (ann 65535 : u16) (ann 65535 : u16)))
        (agree "u16 1/max" (/ (ann 1 : u16) (ann 65535 : u16)))
        (agree-bool "u16 min<max" (< (ann 0 : u16) (ann 65535 : u16)))
        (agree-bool "u16 1<max" (< (ann 1 : u16) (ann 65535 : u16)))
        (agree-bool "u16 max<=1" (<= (ann 65535 : u16) (ann 1 : u16)))
        (agree-bool "u16 max>1" (> (ann 65535 : u16) (ann 1 : u16)))
        (agree-bool "u16 1>=max" (>= (ann 1 : u16) (ann 65535 : u16)))
        (agree-bool
          "u16 max+1<max"
          (< (+ (ann 65535 : u16) (ann 1 : u16)) (ann 65535 : u16)))
        (agree "u16 shl 1 w-1" (shl (ann 1 : u16) 15))
        (agree "u16 shl max 1" (shl (ann 65535 : u16) 1))
        (agree "u16 shr max 1" (shr (ann 65535 : u16) 1))
        (agree "u16 shr max w-1" (shr (ann 65535 : u16) 15))
        (agree "u16 shr (max+1) 1" (shr (+ (ann 65535 : u16) (ann 1 : u16)) 1))
        (agree
          "u16 bit-and/or/xor"
          (bit-xor
            (bit-or (ann 65535 : u16) (ann 1 : u16))
            (bit-and (ann 0 : u16) (ann 65535 : u16))))
        (agree "u16 cast to i8" (cast (+ (ann 65535 : u16) (ann 1 : u16)) : i8))
        (agree "u16 cast to u16" (cast (- (ann 0 : u16) (ann 1 : u16)) : u16))
        (agree
          "u16 typed let wrap"
          (let
            [x : u16 (+ 65535 1)]
            x))
        (agree "u16 ann wrap" (ann (+ 65535 1) : u16))
        (agree "i32 max+1" (+ (ann 2147483647 : i32) (ann 1 : i32)))
        (agree "i32 max+literal" (+ (ann 2147483647 : i32) 1))
        (agree "i32 min-1" (- (ann -2147483648 : i32) (ann 1 : i32)))
        (agree "i32 max*2" (* (ann 2147483647 : i32) (ann 2 : i32)))
        (agree "i32 max*max" (* (ann 2147483647 : i32) (ann 2147483647 : i32)))
        (agree "i32 neg min" (neg (ann -2147483648 : i32)))
        (agree "i32 bit-not 0" (bit-not (ann 0 : i32)))
        (agree "i32 max/3" (/ (ann 2147483647 : i32) (ann 3 : i32)))
        (agree "i32 max%7" (% (ann 2147483647 : i32) (ann 7 : i32)))
        (agree "i32 max/max" (/ (ann 2147483647 : i32) (ann 2147483647 : i32)))
        (agree "i32 1/max" (/ (ann 1 : i32) (ann 2147483647 : i32)))
        (agree "i32 min/7" (/ (ann -2147483648 : i32) (ann 7 : i32)))
        (agree "i32 min%7" (% (ann -2147483648 : i32) (ann 7 : i32)))
        (agree "i32 min/1" (/ (ann -2147483648 : i32) (ann 1 : i32)))
        (agree-bool
          "i32 min<max"
          (< (ann -2147483648 : i32) (ann 2147483647 : i32)))
        (agree-bool "i32 1<max" (< (ann 1 : i32) (ann 2147483647 : i32)))
        (agree-bool "i32 max<=1" (<= (ann 2147483647 : i32) (ann 1 : i32)))
        (agree-bool "i32 max>1" (> (ann 2147483647 : i32) (ann 1 : i32)))
        (agree-bool "i32 1>=max" (>= (ann 1 : i32) (ann 2147483647 : i32)))
        (agree-bool
          "i32 max+1<max"
          (< (+ (ann 2147483647 : i32) (ann 1 : i32)) (ann 2147483647 : i32)))
        (agree "i32 shl 1 w-1" (shl (ann 1 : i32) 31))
        (agree "i32 shl max 1" (shl (ann 2147483647 : i32) 1))
        (agree "i32 shr max 1" (shr (ann 2147483647 : i32) 1))
        (agree "i32 shr max w-1" (shr (ann 2147483647 : i32) 31))
        (agree
          "i32 shr (max+1) 1"
          (shr (+ (ann 2147483647 : i32) (ann 1 : i32)) 1))
        (agree "i32 shr min 1" (shr (ann -2147483648 : i32) 1))
        (agree
          "i32 bit-and/or/xor"
          (bit-xor
            (bit-or (ann 2147483647 : i32) (ann 1 : i32))
            (bit-and (ann -2147483648 : i32) (ann 2147483647 : i32))))
        (agree
          "i32 cast to i8"
          (cast (+ (ann 2147483647 : i32) (ann 1 : i32)) : i8))
        (agree
          "i32 cast to u16"
          (cast (- (ann -2147483648 : i32) (ann 1 : i32)) : u16))
        (agree
          "i32 typed let wrap"
          (let
            [x : i32 (+ 2147483647 1)]
            x))
        (agree "i32 ann wrap" (ann (+ 2147483647 1) : i32))
        (agree "u32 max+1" (+ (ann 4294967295 : u32) (ann 1 : u32)))
        (agree "u32 max+literal" (+ (ann 4294967295 : u32) 1))
        (agree "u32 min-1" (- (ann 0 : u32) (ann 1 : u32)))
        (agree "u32 max*2" (* (ann 4294967295 : u32) (ann 2 : u32)))
        (agree "u32 max*max" (* (ann 4294967295 : u32) (ann 4294967295 : u32)))
        (agree "u32 neg 1" (neg (ann 1 : u32)))
        (agree "u32 bit-not 0" (bit-not (ann 0 : u32)))
        (agree "u32 max/3" (/ (ann 4294967295 : u32) (ann 3 : u32)))
        (agree "u32 max%7" (% (ann 4294967295 : u32) (ann 7 : u32)))
        (agree "u32 max/max" (/ (ann 4294967295 : u32) (ann 4294967295 : u32)))
        (agree "u32 1/max" (/ (ann 1 : u32) (ann 4294967295 : u32)))
        (agree-bool "u32 min<max" (< (ann 0 : u32) (ann 4294967295 : u32)))
        (agree-bool "u32 1<max" (< (ann 1 : u32) (ann 4294967295 : u32)))
        (agree-bool "u32 max<=1" (<= (ann 4294967295 : u32) (ann 1 : u32)))
        (agree-bool "u32 max>1" (> (ann 4294967295 : u32) (ann 1 : u32)))
        (agree-bool "u32 1>=max" (>= (ann 1 : u32) (ann 4294967295 : u32)))
        (agree-bool
          "u32 max+1<max"
          (< (+ (ann 4294967295 : u32) (ann 1 : u32)) (ann 4294967295 : u32)))
        (agree "u32 shl 1 w-1" (shl (ann 1 : u32) 31))
        (agree "u32 shl max 1" (shl (ann 4294967295 : u32) 1))
        (agree "u32 shr max 1" (shr (ann 4294967295 : u32) 1))
        (agree "u32 shr max w-1" (shr (ann 4294967295 : u32) 31))
        (agree
          "u32 shr (max+1) 1"
          (shr (+ (ann 4294967295 : u32) (ann 1 : u32)) 1))
        (agree
          "u32 bit-and/or/xor"
          (bit-xor
            (bit-or (ann 4294967295 : u32) (ann 1 : u32))
            (bit-and (ann 0 : u32) (ann 4294967295 : u32))))
        (agree
          "u32 cast to i8"
          (cast (+ (ann 4294967295 : u32) (ann 1 : u32)) : i8))
        (agree "u32 cast to u16" (cast (- (ann 0 : u32) (ann 1 : u32)) : u16))
        (agree
          "u32 typed let wrap"
          (let
            [x : u32 (+ 4294967295 1)]
            x))
        (agree "u32 ann wrap" (ann (+ 4294967295 1) : u32))
        (agree "i64 max+1" (+ (ann 9223372036854775807 : i64) (ann 1 : i64)))
        (agree "i64 max+literal" (+ (ann 9223372036854775807 : i64) 1))
        (agree "i64 min-1" (- (ann -9223372036854775808 : i64) (ann 1 : i64)))
        (agree "i64 max*2" (* (ann 9223372036854775807 : i64) (ann 2 : i64)))
        (agree
          "i64 max*max"
          (* (ann 9223372036854775807 : i64) (ann 9223372036854775807 : i64)))
        (agree "i64 neg min" (neg (ann -9223372036854775808 : i64)))
        (agree "i64 bit-not 0" (bit-not (ann 0 : i64)))
        (agree "i64 max/3" (/ (ann 9223372036854775807 : i64) (ann 3 : i64)))
        (agree "i64 max%7" (% (ann 9223372036854775807 : i64) (ann 7 : i64)))
        (agree
          "i64 max/max"
          (/ (ann 9223372036854775807 : i64) (ann 9223372036854775807 : i64)))
        (agree "i64 1/max" (/ (ann 1 : i64) (ann 9223372036854775807 : i64)))
        (agree "i64 min/7" (/ (ann -9223372036854775808 : i64) (ann 7 : i64)))
        (agree "i64 min%7" (% (ann -9223372036854775808 : i64) (ann 7 : i64)))
        (agree "i64 min/1" (/ (ann -9223372036854775808 : i64) (ann 1 : i64)))
        (agree-bool
          "i64 min<max"
          (< (ann -9223372036854775808 : i64) (ann 9223372036854775807 : i64)))
        (agree-bool
          "i64 1<max"
          (< (ann 1 : i64) (ann 9223372036854775807 : i64)))
        (agree-bool
          "i64 max<=1"
          (<= (ann 9223372036854775807 : i64) (ann 1 : i64)))
        (agree-bool
          "i64 max>1"
          (> (ann 9223372036854775807 : i64) (ann 1 : i64)))
        (agree-bool
          "i64 1>=max"
          (>= (ann 1 : i64) (ann 9223372036854775807 : i64)))
        (agree-bool
          "i64 max+1<max"
          (<
            (+ (ann 9223372036854775807 : i64) (ann 1 : i64))
            (ann 9223372036854775807 : i64)))
        (agree "i64 shl 1 w-1" (shl (ann 1 : i64) 63))
        (agree "i64 shl max 1" (shl (ann 9223372036854775807 : i64) 1))
        (agree "i64 shr max 1" (shr (ann 9223372036854775807 : i64) 1))
        (agree "i64 shr max w-1" (shr (ann 9223372036854775807 : i64) 63))
        (agree
          "i64 shr (max+1) 1"
          (shr (+ (ann 9223372036854775807 : i64) (ann 1 : i64)) 1))
        (agree "i64 shr min 1" (shr (ann -9223372036854775808 : i64) 1))
        (agree
          "i64 bit-and/or/xor"
          (bit-xor
            (bit-or (ann 9223372036854775807 : i64) (ann 1 : i64))
            (bit-and
              (ann -9223372036854775808 : i64)
              (ann 9223372036854775807 : i64))))
        (agree
          "i64 cast to i8"
          (cast (+ (ann 9223372036854775807 : i64) (ann 1 : i64)) : i8))
        (agree
          "i64 cast to u16"
          (cast (- (ann -9223372036854775808 : i64) (ann 1 : i64)) : u16))
        (agree
          "i64 typed let wrap"
          (let
            [x : i64 (+ 9223372036854775807 1)]
            x))
        (agree "i64 ann wrap" (ann (+ 9223372036854775807 1) : i64))
        (agree "u64 max+1" (+ (ann 18446744073709551615 : u64) (ann 1 : u64)))
        (agree "u64 max+literal" (+ (ann 18446744073709551615 : u64) 1))
        (agree "u64 min-1" (- (ann 0 : u64) (ann 1 : u64)))
        (agree "u64 max*2" (* (ann 18446744073709551615 : u64) (ann 2 : u64)))
        (agree
          "u64 max*max"
          (* (ann 18446744073709551615 : u64) (ann 18446744073709551615 : u64)))
        (agree "u64 neg 1" (neg (ann 1 : u64)))
        (agree "u64 bit-not 0" (bit-not (ann 0 : u64)))
        (agree "u64 max/3" (/ (ann 18446744073709551615 : u64) (ann 3 : u64)))
        (agree "u64 max%7" (% (ann 18446744073709551615 : u64) (ann 7 : u64)))
        (agree
          "u64 max/max"
          (/ (ann 18446744073709551615 : u64) (ann 18446744073709551615 : u64)))
        (agree "u64 1/max" (/ (ann 1 : u64) (ann 18446744073709551615 : u64)))
        (agree-bool
          "u64 min<max"
          (< (ann 0 : u64) (ann 18446744073709551615 : u64)))
        (agree-bool
          "u64 1<max"
          (< (ann 1 : u64) (ann 18446744073709551615 : u64)))
        (agree-bool
          "u64 max<=1"
          (<= (ann 18446744073709551615 : u64) (ann 1 : u64)))
        (agree-bool
          "u64 max>1"
          (> (ann 18446744073709551615 : u64) (ann 1 : u64)))
        (agree-bool
          "u64 1>=max"
          (>= (ann 1 : u64) (ann 18446744073709551615 : u64)))
        (agree-bool
          "u64 max+1<max"
          (<
            (+ (ann 18446744073709551615 : u64) (ann 1 : u64))
            (ann 18446744073709551615 : u64)))
        (agree "u64 shl 1 w-1" (shl (ann 1 : u64) 63))
        (agree "u64 shl max 1" (shl (ann 18446744073709551615 : u64) 1))
        (agree "u64 shr max 1" (shr (ann 18446744073709551615 : u64) 1))
        (agree "u64 shr max w-1" (shr (ann 18446744073709551615 : u64) 63))
        (agree
          "u64 shr (max+1) 1"
          (shr (+ (ann 18446744073709551615 : u64) (ann 1 : u64)) 1))
        (agree
          "u64 bit-and/or/xor"
          (bit-xor
            (bit-or (ann 18446744073709551615 : u64) (ann 1 : u64))
            (bit-and (ann 0 : u64) (ann 18446744073709551615 : u64))))
        (agree
          "u64 cast to i8"
          (cast (+ (ann 18446744073709551615 : u64) (ann 1 : u64)) : i8))
        (agree "u64 cast to u16" (cast (- (ann 0 : u64) (ann 1 : u64)) : u16))
        (agree
          "u64 typed let wrap"
          (let
            [x : u64 (+ 18446744073709551615 1)]
            x))
        (agree "u64 ann wrap" (ann (+ 18446744073709551615 1) : u64))
        (agree
          "let tail u64 div"
          (/
            (let
              [a : u64 (ann 18446744073709551615 : u64)]
              a)
            (ann 9223372036854775808 : u64)))
        (agree-bool
          "let tail u64 cmp"
          (<
            (ann 1 : u64)
            (let
              [a (ann 18446744073709551615 : u64)]
              a)))
        (agree-bool
          "let untyped binding u64 cmp"
          (let
            [a (ann 18446744073709551615 : u64)]
            [b (ann 1 : u64)]
            (< b a)))
        (agree
          "let binding of op i8"
          (let
            [a (+ (ann 127 : i8) (ann 1 : i8))]
            (/ a (ann 2 : i8))))
        (agree
          "match tail u64 div"
          (/
            (match (ann 1 : i64)
              [_ (ann 18446744073709551615 : u64)])
            (ann 9223372036854775808 : u64)))
        (agree
          "match binder u8"
          (match (ann 3 : u8)
            [x (- x (ann 4 : u8))]))
        (agree-bool
          "match binder u64 cmp"
          (match (ann 18446744073709551615 : u64)
            [x (> x (ann 1 : u64))]))
        (agree-bool
          "if tail u64 cmp"
          (<
            (ann 1 : u64)
            (if (= 1 1)
              (ann 18446744073709551615 : u64)
              (ann 0 : u64))))
        (agree
          "if tail i16 wrap"
          (+
            (if (= 1 2)
              (ann 0 : i16)
              (ann 32767 : i16))
            1))
        (agree
          "begin tail u64 shr"
          (shr
            (begin
              ;; lint-allow: no-effect -- the operand's type comes from a begin tail.
              1
              (ann 18446744073709551615 : u64))
            1))
        (agree
          "cond tail u32"
          (- (cond [(= 1 2) (ann 0 : u32)] [else (ann 0 : u32)]) 1))
        (agree
          "when tail u64 rem"
          (%
            (begin
              (when (= 1 1) unit)
              (ann 18446744073709551615 : u64))
            (ann 9223372036854775808 : u64)))
        (agree
          "neg let tail i32"
          (neg
            (let
              [a : i32 (ann -2147483648 : i32)]
              a)))
        (agree
          "bit-not if tail u16"
          (bit-not
            (if (= 1 1)
              (ann 0 : u16)
              (ann 1 : u16))))
        (agree-bool
          "typed let literal arith u8"
          (let
            [x : u8 (+ 200 100)]
            (< x 100)))
        (agree-bool "ann literal arith i8" (< (ann (+ 100 100) : i8) 0))
        (agree
          "set! wraps u8"
          (let
            [x : u8 (ann 250 : u8)]
            (begin
              (set! x (+ x 10))
              x)))
        (agree-bool
          "set! literal arith u8"
          (let
            [x : u8 (ann 0 : u8)]
            (begin
              (set! x (+ 250 10))
              (< x 5))))
        (agree
          "i32 default: unannotated binding wraps"
          (let
            [x 2147483647]
            (+ x 1)))
        (agree "i32 default: literal arithmetic under cast" (+ 2147483647 1))
        (agree
          "i32 default: unannotated min binding wraps"
          (let
            [x -2147483648]
            (- x 1)))
        (agree "i32 default: literal division" (/ (- 0 2147483647) 7))
        (agree-bool "i32 default: literal comparison" (< (+ 2147483647 1) 0))
        (agree "bare literal under cast is exact" 3000000000)
        (agree
          "literal if branch adopts the other branch u8"
          (+
            (if (= 1 1)
              250
              (ann 5 : u8))
            10))
        (agree-bool
          "literal if branch adopts the other branch u64"
          (<
            (ann 1 : u64)
            (if (= 1 2)
              (ann 0 : u64)
              18446744073709551615)))
        (agree "shifted literal adopts its count type" (shl 1 (ann 40 : i64)))
        (agree
          "replace! wraps u8"
          (let
            [x : u8 (ann 0 : u8)]
            (begin
              (replace! x (+ 250 10))
              x)))
        (agree
          "match binder of a literal is i32"
          (match 2147483647
            [x (+ x 1)]))
        (agree "ann i64 context types a literal shift" (ann (shl 1 40) : i64))
        (agree
          "ann i8 context types literal division"
          (ann (/ (+ 100 100) 3) : i8))
        (agree
          "typed let u64 context types literal comparison operands"
          (let
            [x : u64 (/ 18446744073709551615 3)]
            x))
        (agree
          "ann u8 context reaches if branches"
          (ann
            (+
              (if (= 1 1)
                250
                6)
              10)
            : u8))
        (agree
          "ann i64 context reaches bitwise operands"
          (ann (bit-or (shl 1 40) 1) : i64))
        (agree
          "literal match arm adopts another arm's type"
          (+
            (match 1
              [1 250]
              [_ (ann 5 : u8)])
            10))
        (agree
          "literal if branch takes the other branch's u8"
          (+
            (if true
              200
              (+ (ann 0 : u8) 0))
            100))
        (agree
          "literal if branch takes the other branch's i8 under shl"
          (shl
            (if true
              1
              (+ (ann 5 : i8) 0))
            7))
        (agree
          "match arm takes another arm's u8"
          (let
            [x : u8 200]
            (match 0
              [0 (/ (+ 200 100) 3)]
              [_ x])))
        (agree
          "literal if branch takes a let tail's u8"
          (+
            (if true
              200
              (let
                [z (ann 1 : u8)]
                z))
            100))
        (agree
          "literal match arm takes a binder's u8"
          (+
            (match (ann 0 : u8)
              [0 250]
              [n n])
            10))
        (if (and
          (= (sibling-if-u8) 44)
          (=
            (sibling-if-u8)
            (let
              [x : u8 200]
              (cast
                (+
                  (if true
                    200
                    (+ x 0))
                  100)
                : i64))))
          0
          (begin
            (io.println "macro body: literal if branch takes u8")
            1))
        (if (and
          (= (sibling-if-i8-shl) -128)
          (=
            (sibling-if-i8-shl)
            (let
              [y : i8 5]
              (cast
                (shl
                  (if true
                    1
                    (+ y 0))
                  7)
                : i64))))
          0
          (begin
            (io.println "macro body: literal if branch takes i8")
            1))
        (if (and
          (= (sibling-match-u8) 14)
          (=
            (sibling-match-u8)
            (let
              [x : u8 200]
              (cast
                (match 0
                  [0 (/ (+ 200 100) 3)]
                  [_ x])
                : i64))))
          0
          (begin
            (io.println "macro body: match arm takes u8")
            1))
        ;; The checker types a fold without a context i64, and lowering
        ;; evaluates it at i64: checking and lowering agree on its value and
        ;; diagnostics.
        (if (=
          (let
            [a (comptime (+ 2147483647 1))]
            a)
          (ann 2147483648 : i64))
          0
          (begin
            (io.println "untyped let of a fold without a context")
            1))
        (if (=
          (let
            [d (comptime (shl 1 40))]
            d)
          (ann (shl 1 40) : i64))
          0
          (begin
            (io.println "shl fold without a context")
            1))
        (if (= (narrow-wrap) -128)
          0
          (begin
            (io.println "#10921 macro body")
            1))
        (if (= (u64-unsigned) 31)
          0
          (begin
            (io.println "#10941 macro body")
            1))
        (if (= (macro-tails) 1255)
          0
          (begin
            (io.println "macro body tails")
            1))
        (if (= (builtin-shift-arg) (ann (shl 1 40) : i64))
          0
          (begin
            (io.println "builtin i64 argument: shl")
            1))
        (if (= (builtin-mul-arg) (ann (* 1000000 1000000) : i64))
          0
          (begin
            (io.println "builtin i64 argument: mul")
            1))
        (if (= (builtin-index-arg) 7)
          0
          (begin
            (io.println "builtin i64 index argument")
            1)))]
    (if (= mismatches 0)
      42
      mismatches)))