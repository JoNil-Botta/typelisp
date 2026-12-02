(import git_checkout_collision_core as collision)
(import stdlib.arena)
(import stdlib.byte_buf_core as buffer)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.string)

(define (require [ok : bool] [message : (& str)]) : unit
  (unless ok (io.panic (string.copy message))))

(define (new-builder [limits : collision.GitCollisionLimits]) : collision.GitCollisionBuilder
  (match (collision.git-collision-new limits)
    [(Ok builder) builder]
    [(Err _) (io.panic "collision test builder creation failed")]))

(define (test-limits) : collision.GitCollisionLimits
  (collision.GitCollisionLimits
    100002
    100001
    4000000
    4000000
    70000000
    400000000))

(define (insert
  [builder : (&mut collision.GitCollisionBuilder)]
  [parent : collision.GitCollisionParent]
  [exact : (& str)]
  [key : (& str)]
  [kind : collision.GitCollisionKind]) : collision.GitCollisionInsert
  (collision.git-collision-insert!
    builder
    parent
    exact
    key
    (string.string-length key)
    kind))

(define (add-dir
  [builder : (&mut collision.GitCollisionBuilder)]
  [parent : collision.GitCollisionParent]
  [exact : (& str)]
  [key : (& str)]) : collision.GitCollisionParent
  (match (insert builder parent exact key (Directory))
    [(DirectoryAdded id) id]
    [_ (io.panic "collision directory insertion failed")]))

(define (add-file
  [builder : (&mut collision.GitCollisionBuilder)]
  [parent : collision.GitCollisionParent]
  [exact : (& str)]
  [key : (& str)]) : unit
  (require
    (match (insert builder parent exact key (File))
      [(FileAdded) true]
      [_ false])
    "collision file insertion failed"))

(define (expect-error [result : collision.GitCollisionInsert]) : collision.GitCollisionError
  (match result
    [(Err error) error]
    [_ (io.panic "collision was not rejected")]))

(define (context-is?
  [context : (& collision.GitCollisionContext)]
  [expected : (& str)]) : bool
  (and
    (= context.length (string.string-length expected))
    (all? [i (iterator.range 0 context.length)]
      (=
        (array-ref context.escaped i)
        (cast (string.string-ref expected i) : u8)))))

(define (check-binary-framing) : unit
  (let
    [builder : collision.GitCollisionBuilder (new-builder (test-limits))]
    [root : collision.GitCollisionParent
      (collision.git-collision-root (& builder))]
    [bytes : buffer.ByteBufBuilder (buffer.byte-buf-builder-new)]
    [octets : (Array i64 6) (array 0 47 92 58 1 255)]
    (for [byte (& octets)]
      (buffer.byte-buf-builder-push (&mut bytes) (cast (deref byte) : u8)))
    (let
      [binary : String (buffer.byte-buf-builder-finish-string (& bytes))]
      [one-edge : collision.GitCollisionParent
        (add-dir (&mut builder) root "joined" "a/b")]
      [a : collision.GitCollisionParent (add-dir (&mut builder) root "a" "a")]
      [empty : collision.GitCollisionParent
        (add-dir (&mut builder) root "empty" "")]
      (add-file (&mut builder) a "b" "b")
      (add-file (&mut builder) a "empty" "")
      (add-file (&mut builder) empty "a" "a")
      (add-file (&mut builder) one-edge "a" "a")
      (add-file (&mut builder) root (& binary) (& binary))
      (add-file (&mut builder) root "shorter" "/")
      (add-file (&mut builder) root "longer" "a/b/c")
      (let
        [error : collision.GitCollisionError
          (expect-error
            (collision.git-collision-insert!
              (&mut builder)
              root
              "x"
              "a/b ignored"
              3
              (File)))]
        (require
          (match (& error.class)
            [(KindConflict) true]
            [_ false])
          "explicit key length"))
      (let
        [error : collision.GitCollisionError
          (expect-error
            (insert (&mut builder) root "attacker" (& binary) (File)))]
        (require
          (match (& error.class)
            [(KeyAlias) true]
            [_ false])
          "binary key alias")
        (require
          (context-is? (& error.first) "\\x00\\x2f\\x5c\\x3a\\x01\\xff")
          "binary exact context")
        (require
          (context-is?
            (& error.second)
            "\\x61\\x74\\x74\\x61\\x63\\x6b\\x65\\x72")
          "binary alias context"))
      (let
        [error : collision.GitCollisionError
          (expect-error
            (insert (&mut builder) root "joined" "different" (Directory)))]
        (require
          (match (& error.class)
            [(Duplicate) true]
            [_ false])
          "exact duplicate with different key"))
      (let
        [error : collision.GitCollisionError
          (expect-error
            (insert (&mut builder) root (& binary) (& binary) (File)))]
        (require
          (match (& error.class)
            [(Duplicate) true]
            [_ false])
          "duplicate file"))
      (let
        [error : collision.GitCollisionError
          (expect-error
            (collision.git-collision-insert!
              (&mut builder)
              root
              "x"
              ""
              1
              (File)))]
        (require
          (match (& error.class)
            [(InvalidKeyLength) true]
            [_ false])
          "invalid key length")))))

(define (check-permutations) : unit
  (for [seed (iterator.range 0 16)]
    (let
      [builder : collision.GitCollisionBuilder (new-builder (test-limits))]
      [root : collision.GitCollisionParent
        (collision.git-collision-root (& builder))]
      [reverse : bool (= (% seed 2) 1)]
      (for [i (iterator.range 0 32)]
        (let
          [name : String
            (string.int->string (% (+ (* i (+ 1 (* seed 2))) seed) 32))]
          (add-file (&mut builder) root (& name) (& name))))
      (let
        [first : String
          (if reverse
            "case"
            "Case")]
        [second : String
          (if reverse
            "Case"
            "case")]
        (add-file (&mut builder) root (& first) "folded")
        (let
          [error : collision.GitCollisionError
            (expect-error
              (insert (&mut builder) root (& second) "folded" (File)))]
          (require
            (match (& error.class)
              [(KeyAlias) true]
              [_ false])
            "permuted key alias")
          (require
            (context-is? (& error.first) "\\x43\\x61\\x73\\x65")
            "canonical alias first context")
          (require
            (context-is? (& error.second) "\\x63\\x61\\x73\\x65")
            "canonical alias second context")))
      (for [alias (iterator.range 0 2)]
        (let
          [dir-name : String
            (if (= alias 0)
              "Dir"
              "Alias")]
          [file-name : String
            (if (= alias 0)
              "Dir"
              "ALIAS")]
          [key : String (string.int->string (+ alias 32))]
          [error : collision.GitCollisionError
            (if reverse
              (begin
                (add-file (&mut builder) root (& file-name) (& key))
                (expect-error
                  (insert (&mut builder) root (& dir-name) (& key) (Directory))))
              (let
                [parent : collision.GitCollisionParent
                  (add-dir (&mut builder) root (& dir-name) (& key))]
                (add-file (&mut builder) parent "child" "child")
                (expect-error
                  (insert (&mut builder) root (& file-name) (& key) (File)))))]
          (require
            (match (& error.class)
              [(KindConflict) true]
              [_ false])
            "permuted kind/prefix conflict")
          (require
            (if (= alias 0)
              (and
                (context-is? (& error.first) "\\x44\\x69\\x72")
                (context-is? (& error.second) "\\x44\\x69\\x72"))
              (and
                (context-is? (& error.first) "\\x41\\x4c\\x49\\x41\\x53")
                (context-is? (& error.second) "\\x41\\x6c\\x69\\x61\\x73")))
            "canonical kind context"))))))

(define (same-usage?
  [left : (& collision.GitCollisionLimits)]
  [right : (& collision.GitCollisionLimits)]) : bool
  (and
    (= left.nodes right.nodes)
    (= left.edges right.edges)
    (= left.exact-bytes right.exact-bytes)
    (= left.key-bytes right.key-bytes)
    (= left.allocation-bytes right.allocation-bytes)
    (= left.work right.work)))

(define (reject-foreign-parent!
  [builder : (&mut collision.GitCollisionBuilder)]
  [parent : collision.GitCollisionParent]) : unit
  (let
    [before : collision.GitCollisionLimits
      (collision.git-collision-usage builder)]
    [error : collision.GitCollisionError
      (expect-error (insert builder parent "child" "child" (File)))]
    (require
      (match (& error.class)
        [(InvalidParent) true]
        [_ false])
      "foreign parent accepted")
    (require
      (same-usage? (& before) (& (collision.git-collision-usage builder)))
      "foreign parent changed usage")))

(define (check-parents-and-depth) : unit
  (let
    [builder : collision.GitCollisionBuilder (new-builder (test-limits))]
    [root : collision.GitCollisionParent
      (collision.git-collision-root (& builder))]
    [child : collision.GitCollisionParent
      (add-dir (&mut builder) root "one" "")]
    [other : collision.GitCollisionBuilder (new-builder (test-limits))]
    [other-root : collision.GitCollisionParent
      (collision.git-collision-root (& other))]
    [other-child : collision.GitCollisionParent
      (add-dir (&mut other) other-root "two" "")]
    [file-builder : collision.GitCollisionBuilder (new-builder (test-limits))]
    [file-root : collision.GitCollisionParent
      (collision.git-collision-root (& file-builder))]
    [parent : collision.GitCollisionParent child]
    ;; Each first child occupies slot 1. This includes the file, which
    ;; returns FileAdded with no usable parent handle.
    (add-file (&mut file-builder) file-root "file" "file")
    (reject-foreign-parent! (&mut file-builder) child)
    (reject-foreign-parent! (&mut other) root)
    (reject-foreign-parent! (&mut other) child)
    (reject-foreign-parent! (&mut builder) other-child)
    (add-file (&mut other) other-child "child" "child")
    (for [i (iterator.range 0 127)]
      (set! parent (add-dir (&mut builder) parent "nested" "")))
    ;; Reuse both an early handle and the last handle after repeated growth.
    (add-file (&mut builder) parent "leaf" "leaf")
    (add-file (&mut builder) child "child" "child")
    (let
      [frozen : collision.GitCollisionIndex
        (collision.git-collision-freeze builder)]
      [next : collision.GitCollisionBuilder (new-builder (test-limits))]
      [next-root : collision.GitCollisionParent
        (collision.git-collision-root (& next))]
      [next-child : collision.GitCollisionParent
        (add-dir (&mut next) next-root "three" "")]
      (require
        (= (collision.git-collision-frozen-usage (& frozen)).nodes 131)
        "frozen node count")
      (reject-foreign-parent! (&mut next) root)
      (reject-foreign-parent! (&mut next) child)
      (add-file (&mut next) next-child "child" "child"))))

(define (first-directory-parent) : collision.GitCollisionParent
  (let
    [builder : collision.GitCollisionBuilder (new-builder (test-limits))]
    [root : collision.GitCollisionParent
      (collision.git-collision-root (& builder))]
    (add-dir (&mut builder) root "before-rewind" "")))

(define (check-replacement-parent [stale : collision.GitCollisionParent]) : unit
  (let
    [builder : collision.GitCollisionBuilder (new-builder (test-limits))]
    [root : collision.GitCollisionParent
      (collision.git-collision-root (& builder))]
    [child : collision.GitCollisionParent
      (add-dir (&mut builder) root "after-rewind" "")]
    (reject-foreign-parent! (&mut builder) stale)
    (add-file (&mut builder) child "child" "child")))

(define (check-rewound-parent) : unit
  (let
    [scratch (arena.make)]
    [stale : collision.GitCollisionParent
      (with-escape scratch (first-directory-parent))]
    (in-arena scratch (check-replacement-parent stale))
    (arena.destroy-safe! scratch)))

(define (check-budgets) : unit
  (let
    [example : collision.GitCollisionBuilder (new-builder (test-limits))]
    [example-root : collision.GitCollisionParent
      (collision.git-collision-root (& example))]
    (add-file (&mut example) example-root "x" "a")
    (let
      [boundary : collision.GitCollisionLimits
        (collision.git-collision-usage (& example))]
      [equal : collision.GitCollisionBuilder (new-builder boundary)]
      [equal-root : collision.GitCollisionParent
        (collision.git-collision-root (& equal))]
      (add-file (&mut equal) equal-root "x" "a")
      (require
        (same-usage? (& boundary) (& (collision.git-collision-usage (& equal))))
        "exact budget boundaries")
      (require
        (match (collision.git-collision-tighten! (&mut equal) (test-limits))
          [(Err _) true]
          [_ false])
        "budget increase")
      (for [axis (iterator.range 0 6)]
        (let
          [short : collision.GitCollisionLimits boundary]
          (cond
            [(= axis 0) (-= short.nodes 1)]
            [(= axis 1) (-= short.edges 1)]
            [(= axis 2) (-= short.exact-bytes 1)]
            [(= axis 3) (-= short.key-bytes 1)]
            [(= axis 4) (-= short.allocation-bytes 1)]
            [else (-= short.work 1)])
          (let
            [builder : collision.GitCollisionBuilder
              (new-builder (test-limits))]
            [root : collision.GitCollisionParent
              (collision.git-collision-root (& builder))]
            [before : collision.GitCollisionLimits
              (collision.git-collision-usage (& builder))]
            (require
              (match (collision.git-collision-tighten! (&mut builder) short)
                [(Ok) true]
                [_ false])
              "tightening")
            (let
              [error : collision.GitCollisionError
                (expect-error (insert (&mut builder) root "x" "a" (File)))]
              (require
                (match (& error.class)
                  [(NodeBudget) (= axis 0)]
                  [(EdgeBudget) (= axis 1)]
                  [(ExactByteBudget) (= axis 2)]
                  [(KeyByteBudget) (= axis 3)]
                  [(AllocationBudget) (= axis 4)]
                  [(WorkBudget) (= axis 5)]
                  [_ false])
                "one below each budget boundary"))
            (require
              (same-usage?
                (& before)
                (& (collision.git-collision-usage (& builder))))
              "failed insertion changed usage")
            (when
              (or (= axis 2) (= axis 3))
              ;; Retry the same name or key that a partial insertion could have published.
              (add-file
                (&mut builder)
                root
                (if (= axis 2)
                  ""
                  "x")
                (if (= axis 3)
                  ""
                  "a"))))))
      (let
        [under-live : collision.GitCollisionLimits boundary]
        (-= under-live.nodes 1)
        (require
          (match (collision.git-collision-tighten! (&mut equal) under-live)
            [(Err _) true]
            [_ false])
          "tightening below live usage")
        (require
          (match (collision.git-collision-tighten! (&mut equal) boundary)
            [(Ok) true]
            [_ false])
          "failed tightening changed limits"))))
  (let
    [max : i64 collision.git-collision-max]
    (require
      (= (collision.git-collision-add (- max 1) 1) max)
      "addition boundary")
    (require
      (= (collision.git-collision-add max 1) -1)
      "checked addition overflow")
    (require
      (= (collision.git-collision-scale (+ (/ max 9) 1) 9) -1)
      "checked multiplication overflow")
    (require
      (= (collision.git-collision-capacity (+ (/ max 2) 1) max) -1)
      "checked growth overflow")
    (require
      (= (collision.git-collision-allocation-size max) -1)
      "checked allocation alignment overflow")
    (require
      (= (collision.git-collision-input-work (/ max 21)) -1)
      "checked work overflow")))

(define (check-prefix-ladder) : unit
  (let
    [builder : collision.GitCollisionBuilder (new-builder (test-limits))]
    [root : collision.GitCollisionParent
      (collision.git-collision-root (& builder))]
    [source : buffer.ByteBufBuilder (buffer.byte-buf-builder-with-capacity 128)]
    (for [i (iterator.range 0 128)]
      (buffer.byte-buf-builder-push (&mut source) (cast 0 : u8)))
    (let
      [key : String (buffer.byte-buf-builder-finish-string (& source))]
      (for [increasing (iterator.range 0 128)]
        (let
          [width : i64 (- 128 increasing)]
          [name : String (string.int->string width)]
          (require
            (match (collision.git-collision-insert!
              (&mut builder)
              root
              (& name)
              (& key)
              width
              (File))
              [(FileAdded) true]
              [_ false])
            "zero-byte prefix ladder")))
      (let
        [error : collision.GitCollisionError
          (expect-error
            (collision.git-collision-insert!
              (&mut builder)
              root
              "127"
              (& key)
              128
              (File)))]
        (require
          (match (& error.class)
            [(Duplicate) true]
            [_ false])
          "exact lookup wins over a different key hit")
        (require
          (context-is? (& error.first) "\\x31\\x32\\x37")
          "exact conflict context"))
      ;; A rejected insertion must preserve both indexes for later additions and lookups.
      (add-file (&mut builder) root "zero width" "")
      (let
        [error : collision.GitCollisionError
          (expect-error (insert (&mut builder) root "empty alias" "" (File)))]
        (require
          (match (& error.class)
            [(KeyAlias) true]
            [_ false])
          "empty key tracked after prefix ladder")))))

(define (check-wide [count : i64]) : collision.GitCollisionLimits
  (let
    [builder : collision.GitCollisionBuilder (new-builder (test-limits))]
    [root : collision.GitCollisionParent
      (collision.git-collision-root (& builder))]
    (for [i (iterator.range 0 count)]
      ;; A permutation for each power-of-ten size, with a long shared prefix.
      (let
        [name : String
          (str_cat.str-cat
            "0123456789abcdef0123456789abcdef"
            (string.int->string (% (* i 7919) count)))]
        (add-file (&mut builder) root (& name) (& name))))
    (let
      [used : collision.GitCollisionLimits
        (collision.git-collision-usage (& builder))]
      (let
        [error : collision.GitCollisionError
          (expect-error
            (insert
              (&mut builder)
              root
              "duplicate"
              "0123456789abcdef0123456789abcdef0"
              (File)))]
        (require
          (match (& error.class)
            [(KeyAlias) true]
            [_ false])
          "wide key lookup")
        (require
          (context-is?
            (& error.first)
            "\\x30\\x31\\x32\\x33\\x34\\x35\\x36\\x37\\x38\\x39\\x61\\x62\\x63\\x64\\x65\\x66...")
          "truncated original context"))
      (add-file (&mut builder) root "short" "0123456789abcdef0123456789abcdef")
      used)))

(define (git-collision-test-all) : i64
  (check-binary-framing)
  (check-permutations)
  (check-parents-and-depth)
  (check-rewound-parent)
  (check-budgets)
  (check-prefix-ladder)
  (require (= (check-wide 100000).edges 100000) "wide sibling count")
  42)

(test
  git-checkout-collision
  (require (= (git-collision-test-all) 42) "checkout collision tests"))