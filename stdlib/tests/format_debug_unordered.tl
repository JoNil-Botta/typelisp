;; Generated Map/Set Debug is history-independent: entries print ordered by
;; their rendered bytes for the active mode, never by bucket placement.
(import stdlib.clone)
(import stdlib.debug)
(import stdlib.eq)
(import stdlib.format)
(import stdlib.hash)
(import stdlib.hashmap)
(import stdlib.set)
(import stdlib.string)

(defstruct Point
  (x i64)
  (y i64))

(import (stdlib.debug.derive Point) as point-debug)

;; Unequal keys whose Debug deliberately renders identically, so map order
;; falls through to the rendered value.
(defstruct Tag
  (id i64)
  (label String))

(eq.gen Tag)

(hash.gen Tag)

(clone.gen-clone Tag)

;; lint-allow: function-name-case -- exact nominal suffix is the protocol key.
(define (debug-Tag
  [value : (& Tag)]
  [sink : (&mut sink format.Formatter)]
  [_context : format.DebugContext]) : format.FormatResult
  (format.formatter-write-string! sink (string.copy (& value.label)))
  (format.formatter-result sink))

;; A value type without Debug: its map gets no Debug hook but stays usable.
(defstruct Opaque
  (code i64))

(import (set.set i64) as int-set)
(import (set.set String) as text-set)
(import (hashmap.hashmap i64 i64) as int-map)
(import (hashmap.hashmap String i64) as text-map)
(import (hashmap.hashmap String Point) as point-map)
(import (hashmap.hashmap Tag i64) as tag-map)
(import (hashmap.hashmap i64 Opaque) as opaque-map)

(defstruct Bag
  (name String)
  (items int-set.Set))

(import (stdlib.debug.derive Bag) as bag-debug)

;; Insert 0..n-1 and remove them again, forcing growth past `capacity`.
(define (int-set-churn! [s : (&mut s int-set.Set)] [n : i64]) : unit
  (let
    [i : i64 100]
    (while (< i (+ 100 n))
      (int-set.insert-ref! s i)
      (set! i (+ i 1)))
    (set! i 100)
    (while (< i (+ 100 n))
      (int-set.remove-ref! s i)
      (set! i (+ i 1)))))

(define (int-set-direct) : int-set.Set
  (let
    [s : int-set.Set (int-set.with-capacity 4)]
    (int-set.insert! s 5)
    (int-set.insert! s 9)
    s))

(define (int-set-tombstone) : int-set.Set
  (let
    [s : int-set.Set (int-set.with-capacity 4)]
    (int-set.insert! s 1)
    (int-set.insert! s 5)
    (int-set.remove! s 1)
    (int-set.insert! s 9)
    s))

(define (int-set-reversed) : int-set.Set
  (let
    [s : int-set.Set (int-set.with-capacity 4)]
    (int-set.insert! s 9)
    (int-set.insert! s 5)
    s))

(define (int-set-grown [n : i64]) : int-set.Set
  (let
    [s : int-set.Set (int-set.with-capacity 4)]
    (int-set.insert! s 9)
    (int-set-churn! (&mut s) n)
    (int-set.insert! s 5)
    s))

(define (int-set-sets-ok?) : bool
  (let
    [direct : int-set.Set (int-set-direct)]
    [tombstone : int-set.Set (int-set-tombstone)]
    [reversed : int-set.Set (int-set-reversed)]
    [grown8 : int-set.Set (int-set-grown 5)]
    [grown16 : int-set.Set (int-set-grown 12)]
    [expected : String "{5, 9}"]
    (and
      (string.eq (format.format "{:?}" direct) (& expected))
      (string.eq (format.format "{:?}" tombstone) (& expected))
      (string.eq (format.format "{:?}" reversed) (& expected))
      (string.eq (format.format "{:?}" grown8) (& expected))
      (string.eq (format.format "{:?}" grown16) (& expected))
      (> (int-set.capacity (& grown16)) 8))))

(define (int-map-direct) : int-map.Map
  (let
    [m : int-map.Map (int-map.with-capacity 4)]
    (int-map.insert! m 5 50)
    (int-map.insert! m 9 90)
    m))

(define (int-map-tombstone) : int-map.Map
  (let
    [m : int-map.Map (int-map.with-capacity 4)]
    (int-map.insert! m 1 10)
    (int-map.insert! m 5 50)
    (int-map.remove! m 1)
    (int-map.insert! m 9 90)
    m))

(define (int-map-grown) : int-map.Map
  (let
    [m : int-map.Map (int-map.with-capacity 4)]
    [i : i64 100]
    (int-map.insert! m 9 90)
    (while (< i 120)
      (int-map.insert! m i i)
      (set! i (+ i 1)))
    (set! i 100)
    (while (< i 120)
      (match (int-map.remove! m i)
        [_ unit])
      (set! i (+ i 1)))
    (int-map.insert! m 5 50)
    m))

(define (int-maps-ok?) : bool
  (let
    [direct : int-map.Map (int-map-direct)]
    [tombstone : int-map.Map (int-map-tombstone)]
    [grown : int-map.Map (int-map-grown)]
    [expected : String "{5: 50, 9: 90}"]
    (and
      (string.eq (format.format "{:?}" direct) (& expected))
      (string.eq (format.format "{:?}" tombstone) (& expected))
      (string.eq (format.format "{:?}" grown) (& expected)))))

;; "a", "e" and "i" share a home slot at capacity 4.
(define (text-sets-ok?) : bool
  (let
    [direct : text-set.Set (text-set.with-capacity 4)]
    [reused : text-set.Set (text-set.with-capacity 4)]
    [reserved : text-set.Set (text-set.with-capacity 64)]
    [expected : String "{\"a\", \"e\", \"i\"}"]
    (text-set.insert! direct "a")
    (text-set.insert! direct "e")
    (text-set.insert! direct "i")
    (text-set.insert! reused "x")
    (text-set.insert! reused "i")
    (text-set.remove! reused "x")
    (text-set.insert! reused "e")
    (text-set.insert! reused "a")
    (text-set.insert! reserved "e")
    (text-set.insert! reserved "i")
    (text-set.insert! reserved "a")
    (and
      (string.eq (format.format "{:?}" direct) (& expected))
      (string.eq (format.format "{:?}" reused) (& expected))
      (string.eq (format.format "{:?}" reserved) (& expected)))))

(define (text-maps-ok?) : bool
  (let
    [direct : text-map.Map (text-map.with-capacity 4)]
    [reversed : text-map.Map (text-map.with-capacity 4)]
    [expected : String "{\"a\": 1, \"e\": 2, \"i\": 3}"]
    (text-map.insert! direct "a" 1)
    (text-map.insert! direct "e" 2)
    (text-map.insert! direct "i" 3)
    (text-map.insert! reversed "i" 3)
    (text-map.insert! reversed "x" 0)
    (text-map.insert! reversed "e" 2)
    (text-map.remove! reversed "x")
    (text-map.insert! reversed "a" 1)
    (and
      (string.eq (format.format "{:?}" direct) (& expected))
      (string.eq (format.format "{:?}" reversed) (& expected)))))

;; Equal rendered keys order by their rendered values.
(define (rendered-key-ties-ok?) : bool
  (let
    [first : tag-map.Map (tag-map.with-capacity 4)]
    [second : tag-map.Map (tag-map.with-capacity 4)]
    [expected : String "{t: 10, t: 20, u: 5}"]
    (tag-map.insert! first (Tag 1 "t") 20)
    (tag-map.insert! first (Tag 2 "t") 10)
    (tag-map.insert! first (Tag 3 "u") 5)
    (tag-map.insert! second (Tag 3 "u") 5)
    (tag-map.insert! second (Tag 2 "t") 10)
    (tag-map.insert! second (Tag 1 "t") 20)
    (and
      (string.eq (format.format "{:?}" first) (& expected))
      (string.eq (format.format "{:?}" second) (& expected)))))

;; Each mode orders by its own rendered bytes.
(define (modes-ok?) : bool
  (let
    [s : int-set.Set (int-set.with-capacity 4)]
    [empty-set : int-set.Set (int-set.new)]
    [empty-map : int-map.Map (int-map.new)]
    (int-set.insert! s 9)
    (int-set.insert! s 10)
    (and
      (string.eq (format.format "{:?}" s) "{10, 9}")
      (string.eq (format.format "{:x?}" s) "{9, a}")
      (string.eq (format.format "{:X?}" s) "{9, A}")
      (string.eq (format.format "{:#?}" s) "{\n    10,\n    9,\n}")
      (string.eq (format.format "{:?}" empty-set) "{}")
      (string.eq (format.format "{:#?}" empty-set) "{}")
      (string.eq (format.format "{:?}" empty-map) "{}"))))

;; Derived values and derived aggregates holding a Set nest through the hooks.
(define (nested-ok?) : bool
  (let
    [points : point-map.Map (point-map.with-capacity 4)]
    [bag : Bag (Bag "b" (int-set-tombstone))]
    (point-map.insert! points "q" (Point 1 2))
    (point-map.insert! points "p" (Point 3 4))
    (and
      (string.eq
        (format.format "{:?}" points)
        "{\"p\": Point { x: 3, y: 4 }, \"q\": Point { x: 1, y: 2 }}")
      (string.eq
        (format.format "{:#?}" points)
        "{\n    \"p\": Point {\n        x: 3,\n        y: 4,\n    },\n    \"q\": Point {\n        x: 1,\n        y: 2,\n    },\n}")
      (string.eq
        (format.format "{:?}" bag)
        "Bag { name: \"b\", items: {5, 9} }")
      (string.eq
        (format.format "{:#?}" bag)
        "Bag {\n    name: \"b\",\n    items: {\n        5,\n        9,\n    },\n}"))))

;; A map whose value type has no Debug still compiles when it is not formatted.
(define (opaque-map-ok?) : bool
  (let
    [m : opaque-map.Map (opaque-map.new)]
    (opaque-map.insert! m 1 (Opaque 7))
    (= (opaque-map.len (& m)) 1)))

(define (main) : i64
  (if (and
    (int-set-sets-ok?)
    (int-maps-ok?)
    (text-sets-ok?)
    (text-maps-ok?)
    (rendered-key-ties-ok?)
    (modes-ok?)
    (nested-ok?)
    (opaque-map-ok?))
    42
    1))