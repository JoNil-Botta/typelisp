;# Deterministic hash helpers for stdlib collections.
;#
;# This module provides stable, non-cryptographic hash building blocks for
;# future maps, sets, intern tables, and compiler data structures. Hash values
;# are normalized nonnegative `i64` values in `0 <= hash < modulus`.
;#
;# A hash is only a bucket hint. Key users must still compare candidate keys
;# with the matching equality predicate because different keys can collide.
;# These helpers do not allocate; they only inspect scalar values and String
;# bytes/chars already owned by the caller.
;#
;# Usage: `(import stdlib.hash)`
;#
;# ```typelisp
;# (import stdlib.hash)
;# (define (main) : i64
;#   (let [key : String "symbol"]
;#     (hash.combine (hash.string-key (& key)) (hash.i64 7))))
;# ```
(import stdlib.clone)
(import stdlib.comptime)
(import stdlib.eq)
(import stdlib.string as string_mod)
(cfg test (import stdlib.test))

;: Return the fixed hash modulus.
(define (modulus) : i64
  2147483647)

;: Return the fixed multiplier used by `combine` and `string-key`.
(define (multiplier) : i64
  131)

;: Normalize any integer into the public hash range.
(define (normalize [value : i64]) : i64
  (let
    [r1 : i64 (+ (bit-and value 0x7fffffff) (shr value 31))]
    [r2 : i64 (+ (bit-and r1 0x7fffffff) (shr r1 31))]
    (if (< r2 0)
      (+ r2 0x7fffffff)
      (if (>= r2 0x7fffffff)
        (- r2 0x7fffffff)
        r2))))

;: Combine an accumulated hash value with one component hash.
;:
;: The result is deterministic and non-cryptographic. The `+ 1` delimiter keeps
;: `combine 0 0` distinct from an untouched empty accumulator.
(define (combine [seed : i64] [component : i64]) : i64
  (stdlib.hash.combine-normalized
    (stdlib.hash.normalize seed)
    (stdlib.hash.normalize component)))

;: Combine already-normalized hash parts without re-normalizing inputs.
(define (combine-normalized [seed : i64] [component : i64]) : i64
  (let
    [next : i64 (+ (+ (* seed 131) component) 1)]
    [reduced : i64 (+ (bit-and next 0x7fffffff) (shr next 31))]
    (if (>= reduced 0x7fffffff)
      (- reduced 0x7fffffff)
      reduced)))

;: Hash an `i64` key value.
(define (i64 [value : i64]) : i64
  (stdlib.hash.normalize value))

;: Return true when two `i64` keys are equal.
(define (key-i64-eq? [a : i64] [b : i64]) : bool
  (= a b))

;: Hash a `bool` key value.
(define (bool [value : bool]) : i64
  (if value
    1
    0))

;: Return true when two `bool` keys are equal.
(define (key-bool-eq? [a : bool] [b : bool]) : bool
  (= a b))

;: Hash a `char` key value by scalar code.
(define (char [value : char]) : i64
  (stdlib.hash.normalize (cast value : i64)))

;: Return true when two `char` keys have the same scalar code.
(define (key-char-eq? [a : char] [b : char]) : bool
  (= (cast a : i64) (cast b : i64)))

;: Hash borrowed text by walking its current byte/char sequence.
;:
;: Hash values are bucket hints only; key users must still compare candidate keys
;: with the matching equality predicate because different keys can collide.
(define (string-key [key : (& key str)]) : i64
  (let
    [n : i64 (string-length key)]
    [ptr : (Ptr u8)
      (unsafe
        (string-data key))]
    [i : i64 0]
    [end4 : i64 (- n 3)]
    [hash : i64 0]
    (while (< i end4)
      (let
        [b0 : i64
          (cast
            (unsafe
              (ptr-read (ptr-offset ptr i)))
            : i64)]
        [b1 : i64
          (cast
            (unsafe
              (ptr-read (ptr-offset ptr (+ i 1))))
            : i64)]
        [b2 : i64
          (cast
            (unsafe
              (ptr-read (ptr-offset ptr (+ i 2))))
            : i64)]
        [b3 : i64
          (cast
            (unsafe
              (ptr-read (ptr-offset ptr (+ i 3))))
            : i64)]
        [h4 : i64
          (+
            (+
              (+
                (+ (* hash 294499921) (* b0 2248091))
                (+ (* b1 17161) (* b2 131)))
              b3)
            2265384)]
        [reduced : i64 (+ (bit-and h4 0x7fffffff) (shr h4 31))]
        (set!
          hash
          (if (>= reduced 0x7fffffff)
            (- reduced 0x7fffffff)
            reduced))
        (set! i (+ i 4))))
    (when
      (< i n)
      (while (< i n)
        (set!
          hash
          (+
            (+
              (* hash 131)
              (cast
                (unsafe
                  (ptr-read (ptr-offset ptr i)))
                : i64))
            1))
        (set! i (+ i 1)))
      (let
        [reduced : i64 (+ (bit-and hash 0x7fffffff) (shr hash 31))]
        (set!
          hash
          (if (>= reduced 0x7fffffff)
            (- reduced 0x7fffffff)
            reduced))))
    hash))

;: Return true when two borrowed string keys are equal.
(define (key-string-eq? [a : (& a str)] [b : (& b str)]) : bool
  (string_mod.eq a b))

;; Generated hashing reads its operand through shared borrows, as eq.tl's
;; equality does: nothing is copied out or moved, so a hashed value keeps its
;; owner and its cleanup. The hashed type is passed down explicitly; an operand
;; is a place of that type, a shared reference to one, or the value a match
;; through a reference binds for a Copy payload.
;: Return a shared reference to a hash operand.
(defmacro (hash-ref [operand : comptime.Expr]) : comptime.Expr
  (match (type-kind (comptime.expr-type operand))
    ["ref" operand]
    ["mut-ref" `(& (deref ,operand))]
    [_ `(& ,operand)]))

;: Return the value a hash operand of a Copy scalar type holds.
(defmacro (hash-value [operand : comptime.Expr]) : comptime.Expr
  (match (type-kind (comptime.expr-type operand))
    ["ref" `(deref ,operand)]
    ["mut-ref" `(deref ,operand)]
    [_ operand]))

;: Emit one deterministic scalar or aggregate component hash of an operand of
;: type `T`.
(defmacro (inline-hash
  [T : type]
  [operand : comptime.Expr]
  [path-expr : comptime.Expr]) : comptime.Expr
  (let
    [path : String (comptime.expr-string-value path-expr)]
    [value : comptime.Expr `(stdlib.hash.hash-value ,operand)]
    [borrowed : comptime.Expr `(stdlib.hash.hash-ref ,operand)]
    (match (type-kind T)
      ["unit" `1442]
      ["bool"
        `(if ,value
          1705
          1704)]
      ["char" `(stdlib.hash.combine-normalized 17 (cast ,value : i64))]
      ["i64"
        `(stdlib.hash.combine-normalized
          19
          (stdlib.hash.normalize (cast ,value : i64)))]
      ["i32"
        `(stdlib.hash.combine-normalized
          23
          (stdlib.hash.normalize (cast ,value : i64)))]
      ["i16"
        `(stdlib.hash.combine-normalized
          29
          (stdlib.hash.normalize (cast ,value : i64)))]
      ["i8"
        `(stdlib.hash.combine-normalized
          31
          (stdlib.hash.normalize (cast ,value : i64)))]
      ["u64"
        `(stdlib.hash.combine-normalized
          37
          (stdlib.hash.normalize (cast ,value : i64)))]
      ["u32"
        `(stdlib.hash.combine-normalized
          41
          (stdlib.hash.normalize (cast ,value : i64)))]
      ["u16" `(stdlib.hash.combine-normalized 43 (cast ,value : i64))]
      ["u8" `(stdlib.hash.combine-normalized 47 (cast ,value : i64))]
      ["string"
        `(stdlib.hash.combine-normalized 53 (stdlib.hash.string-key ,borrowed))]
      ["struct" `(stdlib.hash.normalize (stdlib.hash.owner-hash ,T ,operand))]
      ["tuple"
        `(let
          [__hash_tuple_value ,borrowed]
          (stdlib.hash.tuple-hash-elements
            ,T
            0
            __hash_tuple_value
            61
            ,path-expr))]
      ["array"
        (if (array-dynamic? T)
          (comptime.comptime-error
            (comptime.string-append
              "hash: unsupported type "
              (comptime.string-append
                (type-key T)
                (comptime.string-append " at " path))))
          (let
            [element-type : comptime.Expr (array-element-type T)]
            [length-expr : comptime.Expr (comptime.expr-int (array-length T))]
            [element-path : String (comptime.string-append path "[]")]
            `(stdlib.hash.inline-fixed-array-hash
              ,element-type
              ,length-expr
              ,borrowed
              ,(comptime.expr-string element-path))))]
      ["enum" `(stdlib.hash.normalize (stdlib.hash.owner-hash ,T ,operand))]
      [_
        (comptime.comptime-error
          (comptime.string-append
            "hash: unsupported type "
            (comptime.string-append
              (type-key T)
              (comptime.string-append " at " path))))])))

;: Emit ordered field hashing for the struct VALUE refers to.
(defmacro (struct-hash-fields
  [T : type]
  [index-expr : comptime.Expr]
  [value : comptime.Expr]
  [seed : comptime.Expr]
  [path-expr : comptime.Expr]) : comptime.Expr
  (let
    [path : String (comptime.expr-string-value path-expr)]
    (match index-expr
      [(comptime.Expr.Int index)
        (if (>= index (struct-field-count T))
          seed
          (let
            [field-name : String (struct-field-name T index)]
            [field-type : comptime.Expr (struct-field-type T index)]
            [field-value : comptime.Expr
              (comptime.expr-struct-get value field-name)]
            [field-path : String
              (comptime.string-append
                path
                (comptime.string-append "." field-name))]
            [next-index : comptime.Expr (comptime.expr-int (+ index 1))]
            [position-expr : comptime.Expr (comptime.expr-int (+ 1000 index))]
            [next-seed : comptime.Expr
              `(stdlib.hash.combine-normalized
                (stdlib.hash.combine-normalized ,seed ,position-expr)
                (stdlib.hash.inline-hash
                  ,field-type
                  ,field-value
                  ,(comptime.expr-string field-path)))]
            `(stdlib.hash.struct-hash-fields
              ,T
              ,next-index
              ,value
              ,next-seed
              ,path-expr)))]
      [_
        (comptime.comptime-error
          "hash: struct field index must be an integer literal")])))

;: Emit ordered element hashing for the tuple VALUE refers to.
(defmacro (tuple-hash-elements
  [T : type]
  [index-expr : comptime.Expr]
  [value : comptime.Expr]
  [seed : comptime.Expr]
  [path-expr : comptime.Expr]) : comptime.Expr
  (let
    [path : String (comptime.expr-string-value path-expr)]
    (match index-expr
      [(comptime.Expr.Int index)
        (if (>= index (tuple-element-count T))
          seed
          (let
            [element-type : comptime.Expr (tuple-element-type T index)]
            [element-value : comptime.Expr
              (comptime.expr-tuple-ref `(deref ,value) index)]
            [element-path : String
              (comptime.string-append
                path
                (comptime.string-append
                  "["
                  (comptime.string-append (comptime.int->string index) "]")))]
            [next-index : comptime.Expr (comptime.expr-int (+ index 1))]
            [position-expr : comptime.Expr (comptime.expr-int (+ 2000 index))]
            [next-seed : comptime.Expr
              `(stdlib.hash.combine-normalized
                (stdlib.hash.combine-normalized ,seed ,position-expr)
                (stdlib.hash.inline-hash
                  ,element-type
                  ,element-value
                  ,(comptime.expr-string element-path)))]
            `(stdlib.hash.tuple-hash-elements
              ,T
              ,next-index
              ,value
              ,next-seed
              ,path-expr)))]
      [_
        (comptime.comptime-error
          "hash: tuple element index must be an integer literal")])))

;: Emit allocation-free traversal of the fixed array VALUE refers to.
(defmacro (inline-fixed-array-hash
  [element-type : type]
  [length-expr : comptime.Expr]
  [value : comptime.Expr]
  [path-expr : comptime.Expr]) : comptime.Expr
  `(let
    [__hash_array ,value]
    [__hash_i : i64 0]
    [__hash_seed : i64 67]
    (while (< __hash_i ,length-expr)
      (set!
        __hash_seed
        (stdlib.hash.combine-normalized
          (stdlib.hash.combine-normalized __hash_seed (+ 3000 __hash_i))
          (stdlib.hash.inline-hash
            ,element-type
            (__tl_array-ref (deref __hash_array) __hash_i)
            ,path-expr)))
      (set! __hash_i (+ __hash_i 1)))
    __hash_seed))

;: Emit ordered hashing for one matched enum variant's payloads.
(defmacro (enum-hash-payloads
  [enum-type : type]
  [enum-value : comptime.Expr]
  [variant-index-expr : comptime.Expr]
  [payload-index-expr : comptime.Expr]
  [seed : comptime.Expr]
  [path-expr : comptime.Expr]) : comptime.Expr
  (let
    [path : String (comptime.expr-string-value path-expr)]
    (match variant-index-expr
      [(comptime.Expr.Int variant-index)
        (match payload-index-expr
          [(comptime.Expr.Int payload-index)
            (if (>=
              payload-index
              (enum-variant-payload-count enum-type variant-index))
              seed
              (let
                [payload-name : String
                  (comptime.string-append
                    (comptime.string-append
                      (comptime.string-append
                        "__hash_v"
                        (comptime.int->string variant-index))
                      "_p")
                    (comptime.int->string payload-index))]
                [payload-value : comptime.Expr (comptime.expr-var payload-name)]
                [payload-type : comptime.Expr
                  (enum-variant-payload-type
                    enum-type
                    variant-index
                    payload-index)]
                [variant-name : String
                  (enum-variant-name enum-type variant-index)]
                [payload-path : String
                  (comptime.string-append
                    path
                    (comptime.string-append
                      "."
                      (comptime.string-append
                        variant-name
                        (comptime.string-append
                          "["
                          (comptime.string-append
                            (comptime.int->string payload-index)
                            "]")))))]
                [next-index : comptime.Expr
                  (comptime.expr-int (+ payload-index 1))]
                [position-expr : comptime.Expr
                  (comptime.expr-int (+ 4000 payload-index))]
                [next-seed : comptime.Expr
                  `(stdlib.hash.combine-normalized
                    (stdlib.hash.combine-normalized ,seed ,position-expr)
                    (stdlib.hash.inline-hash
                      ,payload-type
                      ,payload-value
                      ,(comptime.expr-string payload-path)))]
                `(stdlib.hash.enum-hash-payloads
                  ,enum-type
                  ,enum-value
                  ,variant-index-expr
                  ,next-index
                  ,next-seed
                  ,path-expr)))]
          [_
            (comptime.comptime-error
              "hash: enum payload index must be an integer literal")])]
      [_
        (comptime.comptime-error
          "hash: enum variant index must be an integer literal")])))

;: Emit a staged match through VALUE, a shared reference to a `T` enum, with
;: variant and payload domain separation.
(defmacro (enum-hash-dispatch
  [value-type : type]
  [value : comptime.Expr]
  [variant-index-expr : comptime.Expr]
  [path-expr : comptime.Expr]) : comptime.Expr
  (match variant-index-expr
    [(comptime.Expr.Int variant-index)
      (if (>= variant-index (enum-variant-count value-type))
        `0
        (let
          [variant-name : String (enum-variant-name value-type variant-index)]
          [payload-count : i64
            (enum-variant-payload-count value-type variant-index)]
          [payload-prefix : String
            (comptime.string-append
              (comptime.string-append
                "__hash_v"
                (comptime.int->string variant-index))
              "_p")]
          [pattern : comptime.Pattern
            (comptime.pattern-variant
              variant-name
              (comptime.pattern-list-bindings payload-prefix payload-count))]
          [variant-seed : comptime.Expr
            (comptime.expr-int (+ (+ (* 71 131) (+ 5000 variant-index)) 1))]
          [body : comptime.Expr
            `(stdlib.hash.enum-hash-payloads
              ,value-type
              ,value
              ,variant-index-expr
              0
              ,variant-seed
              ,path-expr)]
          [next-index : comptime.Expr (comptime.expr-int (+ variant-index 1))]
          [fallback : comptime.Expr
            `(stdlib.hash.enum-hash-dispatch
              ,value-type
              ,value
              ,next-index
              ,path-expr)]
          (comptime.expr-match
            value
            (comptime.match-arm-list-cons
              (comptime.match-arm pattern body)
              (comptime.match-arm-list-cons
                (comptime.match-arm (comptime.pattern-wildcard) fallback)
                (comptime.match-arm-list-empty))))))]
    [_
      (comptime.comptime-error
        "hash: enum variant index must be an integer literal")]))

;: Emit a call of nominal `T`'s canonical `hash-<kebab-name>` owner hook.
(defmacro (owner-hash [T : type (:kind struct enum)] [operand : comptime.Expr]) : comptime.Expr
  `(stdlib.eq.owner-hook-call
    ,T
    (stdlib.eq.owner-hook-name
      ,T
      (stdlib.clone.nominal-hook-name
        ,T
        "hash-"
        "hash: "
        "nominal name is empty")
      "hash")
    "hash"
    ,operand
    unit))

;: Generate nominal `T`'s canonical `hash-<kebab-name>` owner hook.
;:
;: Call it from `T`'s exact canonical owner module, after its `eq-<kebab-name>`
;: hook (from `(eq.gen T)` or written by hand) and after the hooks of the
;: nominal types `T` holds. The emitted function hashes a shared borrow with
;: the same field order and scalar encodings as `(eq.gen T)` compares, so
;: generated pairs keep the law that equal values hash equally; a hand-written
;: pair must keep it too. Repeating the identical call is idempotent; a
;: same-name value already in the owner module is a collision.
(defmacro (gen [T : type (:kind struct enum)]) : Decls
  (let
    [owner : String (type-nominal-module T)]
    [caller : String (comptime.current-module)]
    (if (string-eq owner caller)
      unit
      (let
        [owner-display : String
          (if (string-eq owner "")
            "<root>"
            owner)]
        [caller-display : String
          (if (string-eq caller "")
            "<root>"
            caller)]
        (comptime.comptime-error
          (comptime.string-append
            "hash.gen: "
            (comptime.string-append
              (type-nominal-name T)
              (comptime.string-append
                " must be generated in its canonical owner module "
                (comptime.string-append
                  owner-display
                  (comptime.string-append
                    " (current module "
                    (comptime.string-append caller-display ")")))))))))
    `(stdlib.hash.gen-named
      ,T
      (stdlib.clone.nominal-hook-name
        ,T
        "hash-"
        "hash.gen: "
        "nominal root name is empty")
      (stdlib.eq.owner-hook-name
        ,T
        (stdlib.clone.nominal-hook-name
          ,T
          "eq-"
          "hash.gen: "
          "nominal root name is empty")
        "eq"))))

;: Emit the hash hook once its name is computed. Evaluating the third
;: argument has already validated the owner's equality hook.
(defmacro (gen-named
  [T : type (:kind struct enum)]
  [hook-name : String]
  [_eq-hook : String]) : Decls
  (let
    [owner : String (type-nominal-module T)]
    [owner-display : String
      (if (string-eq owner "")
        "<root>"
        owner)]
    [function-name-text : String (comptime.expr-string-value hook-name)]
    (if (comptime.module-value? owner function-name-text)
      (comptime.comptime-error
        (comptime.string-append
          "hash.gen: generated name collision for "
          (comptime.string-append
            function-name-text
            (comptime.string-append " in canonical owner module " owner-display))))
      unit)
    (let
      [function-name : comptime.Expr (comptime.expr-var function-name-text)]
      [body : comptime.Expr
        (match (type-kind T)
          ["struct" `(stdlib.hash.struct-hash-fields ,T 0 value 59 "value")]
          [_ `(stdlib.hash.enum-hash-dispatch ,T value 0 "value")])]
      `(define (,function-name [value : (& value ,T)]) : i64
        ,body))))

;: Generate a deterministic, unkeyed hash adapter module for finite `T`.
;:
;: Its `hash` hashes a shared borrow of a `T` value without moving or copying
;: it (a `unit` operand, which has no reference form, is passed by value). A nominal `T` delegates to its canonical `hash-<kebab-name>` owner hook;
;: scalars, `String`, tuples, and fixed arrays hash structurally. Values equal
;: under `(eq.eq T)` receive equal hashes for generated hooks. Collisions and
;: adversarial hash-flood resistance are outside this v1 API; consumers must
;: still compare candidate keys.
(defmacro (hash [T : type]) : Module
  (let
    [module-name : comptime.Expr
      (comptime.expr-var
        (comptime.string-append "stdlib.hash.generated." (type-key T)))]
    (match (type-kind T)
      ;; A unit reference has no runtime representation, so a unit operand is
      ;; passed by value.
      ["unit"
        `(begin
          (module ,module-name)
          (import stdlib.hash)
          (define (hash [value : unit]) : i64
            (stdlib.hash.combine 11 0)))]
      [_
        (let
          ;; A borrowed `String` place is a `str` view.
          [operand-type : comptime.Expr
            (if (string-eq (type-kind T) "string")
              (comptime.expr-var "str")
              T)]
          `(begin
            (module ,module-name)
            (import stdlib.hash)
            (define (hash [value : (& value ,operand-type)]) : i64
              (stdlib.hash.inline-hash ,T value "value"))))])))

(test
  hash-api
  (let
    [empty : String ""]
    [a : String "a"]
    [ab : String "ab"]
    [abc : String "abc"]
    [abcd : String "abcd"]
    [abcdefgh : String "abcdefgh"]
    [ba : String "ba"]
    [a-newline-b : String "a\nb"]
    [bc : String "bc"]
    [joined : String (string_mod.append a bc)]
    [same : String "same"]
    [same-copy : String (string_mod.append "sa" "me")]
    [different : String "different"]
    [edge : String "edge\ncase"]
    [range-min : i64 (stdlib.hash.i64 -9223372036854775808)]
    [range-max : i64 (stdlib.hash.i64 9223372036854775807)]
    [range-combine : i64 (stdlib.hash.combine -1 -1)]
    [range-empty : i64 (stdlib.hash.string-key (& empty))]
    [range-edge : i64 (stdlib.hash.string-key (& edge))]
    (test.assert-true
      (= (stdlib.hash.modulus) 2147483647)
      "hash-api: (= (modulus) 2147483647)")
    (test.assert-true
      (= (stdlib.hash.multiplier) 131)
      "hash-api: (= (multiplier) 131)")
    (test.assert-true
      (= (stdlib.hash.normalize 2147483647) 0)
      "hash-api: (= (normalize 2147483647) 0)")
    (test.assert-true
      (= (stdlib.hash.normalize -1) 2147483646)
      "hash-api: (= (normalize -1) 2147483646)")
    (test.assert-true (= (stdlib.hash.i64 42) 42) "hash-api: (= (i64 42) 42)")
    (test.assert-true
      (= (stdlib.hash.i64 -42) 2147483605)
      "hash-api: (= (i64 -42) 2147483605)")
    (test.assert-true
      (= (stdlib.hash.bool false) 0)
      "hash-api: (= (bool false) 0)")
    (test.assert-true
      (= (stdlib.hash.bool true) 1)
      "hash-api: (= (bool true) 1)")
    (test.assert-true
      (= (stdlib.hash.char 'A') 65)
      "hash-api: (= (char 'A') 65)")
    (test.assert-true
      (= (stdlib.hash.char '\n') 10)
      "hash-api: (= (char '\\n') 10)")
    (test.assert-true
      (= (stdlib.hash.combine 0 0) 1)
      "hash-api: (= (combine 0 0) 1)")
    (test.assert-true
      (= (stdlib.hash.combine 42 7) 5510)
      "hash-api: (= (combine 42 7) 5510)")
    (test.assert-true
      (= (stdlib.hash.string-key (& empty)) 0)
      "hash-api: (= (string-key (& empty)) 0)")
    (test.assert-true
      (= (stdlib.hash.string-key (& a)) 98)
      "hash-api: (= (string-key (& a)) 98)")
    (test.assert-true
      (= (stdlib.hash.string-key (& ab)) 12937)
      "hash-api: (= (string-key (& ab)) 12937)")
    (test.assert-true
      (= (stdlib.hash.string-key (& abc)) 1694847)
      "hash-api: (= (string-key (& abc)) 1694847)")
    (test.assert-true
      (= (stdlib.hash.string-key (& abcd)) 222025058)
      "hash-api: (= (string-key (& abcd)) 222025058)")
    (test.assert-true
      (= (stdlib.hash.string-key (& abcdefgh)) 1379066653)
      "hash-api: (= (string-key (& abcdefgh)) 1379066653)")
    (test.assert-true
      (= (stdlib.hash.string-key (& ba)) 13067)
      "hash-api: (= (string-key (& ba)) 13067)")
    (test.assert-true
      (= (stdlib.hash.string-key (& a-newline-b)) 1683318)
      "hash-api: (= (string-key (& a-newline-b)) 1683318)")
    (test.assert-true
      (= (stdlib.hash.i64 42) (stdlib.hash.i64 (+ 40 2)))
      "hash-api: (= (i64 42) (i64 (+ 40 2)))")
    (test.assert-true
      (= (stdlib.hash.bool true) (stdlib.hash.bool (not false)))
      "hash-api: (= (bool true) (bool (not false)))")
    (test.assert-true
      (= (stdlib.hash.char 'A') (stdlib.hash.char (string-ref "A" 0)))
      "hash-api: (= (char 'A') (char (string-ref \"A\" 0)))")
    (test.assert-true
      (= (stdlib.hash.string-key (& abc)) (stdlib.hash.string-key (& joined)))
      "hash-api: (= (string-key (& abc)) (string-key (& joined)))")
    (test.assert-true
      (stdlib.hash.key-i64-eq? 5 5)
      "hash-api: (key-i64-eq? 5 5)")
    (test.assert-true
      (not (stdlib.hash.key-i64-eq? 5 6))
      "hash-api: (not (key-i64-eq? 5 6))")
    (test.assert-true
      (stdlib.hash.key-bool-eq? true true)
      "hash-api: (key-bool-eq? true true)")
    (test.assert-true
      (not (stdlib.hash.key-bool-eq? true false))
      "hash-api: (not (key-bool-eq? true false))")
    (test.assert-true
      (stdlib.hash.key-char-eq? 'x' 'x')
      "hash-api: (key-char-eq? 'x' 'x')")
    (test.assert-true
      (not (stdlib.hash.key-char-eq? 'x' (string-ref "y" 0)))
      "hash-api: (not (key-char-eq? 'x' (string-ref \"y\" 0)))")
    (test.assert-true
      (stdlib.hash.key-string-eq? (& same) (& same-copy))
      "hash-api: (key-string-eq? (& same) (& same-copy))")
    (test.assert-true
      (not (stdlib.hash.key-string-eq? (& same) (& different)))
      "hash-api: (not (key-string-eq? (& same) (& different)))")
    (test.assert-true
      (= (stdlib.hash.i64 0) (stdlib.hash.i64 2147483647))
      "hash-api: (= (i64 0) (i64 2147483647))")
    (test.assert-true
      (not (stdlib.hash.key-i64-eq? 0 2147483647))
      "hash-api: (not (key-i64-eq? 0 2147483647))")
    (test.assert-true
      (= (stdlib.hash.combine 0 131) (stdlib.hash.combine 1 0))
      "hash-api: (= (combine 0 131) (combine 1 0))")
    (test.assert-true
      (not (stdlib.hash.key-i64-eq? 0 1))
      "hash-api: (not (key-i64-eq? 0 1))")
    (test.assert-true
      (if (>= range-min 0)
        (< range-min (stdlib.hash.modulus))
        false)
      "hash-api: (if (>= range-min 0) (< range-min (modulus)) false)")
    (test.assert-true
      (if (>= range-max 0)
        (< range-max (stdlib.hash.modulus))
        false)
      "hash-api: (if (>= range-max 0) (< range-max (modulus)) false)")
    (test.assert-true
      (if (>= range-combine 0)
        (< range-combine (stdlib.hash.modulus))
        false)
      "hash-api: (if (>= range-combine 0) (< range-combine (modulus)) false)")
    (test.assert-true
      (if (>= range-empty 0)
        (< range-empty (stdlib.hash.modulus))
        false)
      "hash-api: (if (>= range-empty 0) (< range-empty (modulus)) false)")
    (test.assert-true
      (if (>= range-edge 0)
        (< range-edge (stdlib.hash.modulus))
        false)
      "hash-api: (if (>= range-edge 0) (< range-edge (modulus)) false)")))