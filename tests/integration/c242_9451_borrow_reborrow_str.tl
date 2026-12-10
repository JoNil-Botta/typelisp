(import stdlib.string)

(defstruct TextHolder
  (:lifetimes text)
  (view (& text str)))

(defstruct MutHolder
  (:lifetimes inner)
  (slot (&mut inner i64)))

(define (reborrow-str-view [r : (& r str)]) : i64
  (match (& r)
    [s (string.string-length s)]))

(define (borrow-owned-str [s : String]) : i64
  (match (& s)
    [v (string.string-length v)]))

(define (borrow-arena-str) : i64
  (with-arena
    a
    (let
      [s (string.copy "arena")]
      (match (& s)
        [v (string.string-length v)]))))

(define (reborrow-field-str [h : (& outer (TextHolder text))]) : i64
  (match (& h.view)
    [s (string.string-length s)]))

(define (reborrow-mut-field-through-shared [h : (& outer (MutHolder inner))]) : i64
  (match (& h.slot)
    [r (deref r)]))

(define (reborrow-mut-param [r : (&mut r i64)]) : i64
  (let
    [before : i64
      (match (& r)
        [shared (deref shared)])]
    (match (&mut r)
      [m (set! (deref m) (+ (deref m) 4))])
    (+ before (deref r))))

(define (get-string) : String
  (string.copy "temp"))

(define (take-str [s : (& s str)]) : i64
  (string.string-length s))

(define (make-ref-tuple [r : (& r i64)]) : (Tuple (& r i64) i64)
  (tuple r 2))

(define (read-ref-tuple [p : (& p (Tuple (& r i64) i64))]) : i64
  (+ (deref (tuple-ref p 0)) (tuple-ref p 1)))

(defmacro (splice-plain-and-region [expr : Expr]) : Expr
  `(let
    [plain-len : i64 (string.string-length (& ,expr))]
    [region-len : i64
      (with-arena
        a
        (let
          [scoped ,expr]
          (string.string-length (& scoped))))]
    (+ plain-len region-len)))

(define (exercise-macro-region-conflict) : i64
  (splice-plain-and-region (string.copy "xy")))

(define (main) : i64
  (let
    [owned : String (string.copy "hello")]
    [holder : (TextHolder owned) (TextHolder (& owned))]
    [boxed : (Box i64) (box 3)]
    [mut-field-val : i64
      (let
        [mh : (MutHolder boxed) (MutHolder (&mut (deref boxed)))]
        (reborrow-mut-field-through-shared (& mh)))]
    [mut-param-val : i64 (reborrow-mut-param (&mut (deref boxed)))]
    [x : i64 5]
    [temp-str-val : i64 (take-str (& (get-string)))]
    [temp-tuple-val : i64 (read-ref-tuple (& (make-ref-tuple (& x))))]
    [macro-val : i64 (exercise-macro-region-conflict)]
    (+
      (reborrow-str-view (& owned))
      (reborrow-field-str (& holder))
      (borrow-owned-str owned)
      (borrow-arena-str)
      mut-field-val
      mut-param-val
      temp-str-val
      temp-tuple-val
      macro-val)))