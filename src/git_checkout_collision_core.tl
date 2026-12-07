;; Component-framed destination checks for the native checkout planner.
(import stdlib.byte_buf_core as buffer)
(import stdlib.iterator)
(import stdlib.string)

(defenum GitCollisionKind
  (Directory)
  (File))

(defstruct GitCollisionParent
  (builder-id i64 (:opaque))
  (node i64 (:opaque)))

(defstruct GitCollisionLimits
  (nodes i64)
  (edges i64)
  (exact-bytes i64)
  (key-bytes i64)
  (allocation-bytes i64)
  (work i64))

(defenum GitCollisionClass
  (InvalidParent)
  (ParentIsFile)
  (Duplicate)
  (KeyAlias)
  (KindConflict)
  (InvalidKeyLength)
  (NodeBudget)
  (EdgeBudget)
  (ExactByteBudget)
  (KeyByteBudget)
  (AllocationBudget)
  (WorkBudget)
  (Overflow)
  (InvalidLimits))

;; Up to 16 original bytes as ASCII \xHH, followed by "..." when truncated.
(defstruct GitCollisionContext
  (length i64)
  (escaped (Array u8 67)))

(defstruct GitCollisionError
  (class GitCollisionClass)
  (first GitCollisionContext)
  (second GitCollisionContext))

;; Each entry owns two links, one for exact spelling and one for the key.
;; A link has a byte range, a child index root, and a radix branch slot.
;; In each radix tree 0 is empty, -id is a leaf, and +id is a branch.
;; Branch id also identifies a representative leaf in that branch.
(defstruct GitCollisionLink
  (start i64)
  (width i64)
  (children i64)
  (bit i64)
  (zero i64)
  (one i64))

(defstruct GitCollisionNode
  (directory bool)
  (links (Array GitCollisionLink 2)))

(defstruct GitCollisionBuilder
  (id i64 (:opaque))
  (limits GitCollisionLimits (:opaque))
  (used GitCollisionLimits (:opaque))
  (nodes (__tl_dyn-array GitCollisionNode) (:opaque))
  (bytes buffer.ByteBufBuilder (:opaque)))

(defstruct GitCollisionIndex
  (sealed GitCollisionBuilder (:opaque)))

(defenum GitCollisionStart
  (:must-use)
  (Ok GitCollisionBuilder)
  (Err GitCollisionError))

(defenum GitCollisionInsert
  (:must-use)
  (DirectoryAdded GitCollisionParent)
  (FileAdded)
  (Err GitCollisionError))

(defenum GitCollisionTighten
  (:must-use)
  (Ok)
  (Err GitCollisionError))

(defenum GitCollisionCheck
  (Fits)
  (Exceeds GitCollisionClass))

(define git-collision-max : i64
  9223372036854775807)
(define git-collision-record-bytes : i64
  (comptime (size-of (type GitCollisionNode))))
(define git-collision-hex : String
  "0123456789abcdef")

;; One counter for this linked module, independent of all builder arenas.
;; Only atomic accesses to the counter are allowed.
(defstruct GitCollisionIds
  (:opaque)
  (last i64))

(define git-collision-ids : GitCollisionIds
  (GitCollisionIds 0))

(define (git-collision-error [class : GitCollisionClass]) : GitCollisionError
  (let
    [empty : GitCollisionContext (GitCollisionContext 0 (make-array u8 67))]
    (GitCollisionError class empty empty)))

;; All arithmetic helpers take nonnegative counts, with -1 as overflow.
(define (git-collision-min [left : i64] [right : i64]) : i64
  (if (< left right)
    left
    right))

(define (git-collision-add [left : i64] [right : i64]) : i64
  (if (or (< left 0) (< right 0) (> right (- git-collision-max left)))
    -1
    (+ left right)))

(define (git-collision-scale [count : i64] [width : i64]) : i64
  (if (or (< count 0) (<= width 0) (> count (/ git-collision-max width)))
    -1
    (* count width)))

;; Both native arenas align array allocations to eight bytes.
(define (git-collision-allocation-size [bytes : i64]) : i64
  (let
    [padded : i64 (git-collision-add bytes 7)]
    (if (< padded 0)
      -1
      (bit-and padded -8))))

(define (git-collision-capacity [old : i64] [needed : i64]) : i64
  (if (<= needed old)
    old
    (let
      [doubled : i64 (git-collision-add old old)]
      (if (< doubled 0)
        -1
        (if (> needed doubled)
          needed
          doubled)))))

(define (git-collision-check
  [used : (& GitCollisionLimits)]
  [limit : (& GitCollisionLimits)]) : GitCollisionCheck
  (cond
    [(> used.nodes limit.nodes) (Exceeds (NodeBudget))]
    [(> used.edges limit.edges) (Exceeds (EdgeBudget))]
    [(> used.exact-bytes limit.exact-bytes) (Exceeds (ExactByteBudget))]
    [(> used.key-bytes limit.key-bytes) (Exceeds (KeyByteBudget))]
    [(> used.allocation-bytes limit.allocation-bytes)
      (Exceeds (AllocationBudget))]
    [(> used.work limit.work) (Exceeds (WorkBudget))]
    [else (Fits)]))

(define (git-collision-new [limits : GitCollisionLimits]) : GitCollisionStart
  (let
    [used : GitCollisionLimits
      (GitCollisionLimits 1 0 0 0 (+ git-collision-record-bytes 8) 0)]
    (match (git-collision-check (& used) (& limits))
      [(Exceeds class) (Err (git-collision-error class))]
      [(Fits)
        (let
          ;; Unchecked only for the raw atomic ID counter; no caller code runs.
          [counter : (MutPtr i64)
            (unsafe
              (ptr-addr-of git-collision-ids.last))]
          [last : i64
            (unsafe
              (atomic-load counter))]
          ;; The successful CAS reserves the ID across threads. Never
          ;; recycle it, even after freeze or rewind of the builder's arena.
          [id : i64 0]
          (while (= id 0)
            (when
              (= last git-collision-max)
              (return (Err (git-collision-error (Overflow)))))
            (let
              [next : i64 (+ last 1)]
              [observed : i64
                (unsafe
                  (atomic-cas! counter last next))]
              (if (= observed last)
                (set! id next)
                (set! last observed))))
          (let
            [nodes : (__tl_dyn-array GitCollisionNode)
              (__tl_make-array GitCollisionNode 1)]
            (set! (array-ref nodes 0).directory true)
            (Ok
              (GitCollisionBuilder
                id
                limits
                used
                nodes
                (buffer.byte-buf-builder-with-capacity 1)))))])))

(define (git-collision-root [builder : (& GitCollisionBuilder)]) : GitCollisionParent
  (GitCollisionParent builder.id 0))

(define (git-collision-usage [builder : (& GitCollisionBuilder)]) : GitCollisionLimits
  (GitCollisionLimits
    builder.used.nodes
    builder.used.edges
    builder.used.exact-bytes
    builder.used.key-bytes
    builder.used.allocation-bytes
    builder.used.work))

(define (git-collision-frozen-usage [index : (& GitCollisionIndex)]) : GitCollisionLimits
  (git-collision-usage (& index.sealed)))

(define (git-collision-tighten!
  [builder : (&mut GitCollisionBuilder)]
  [limits : GitCollisionLimits]) : GitCollisionTighten
  (match (git-collision-check (& limits) (& builder.limits))
    [(Exceeds _) (return (Err (git-collision-error (InvalidLimits))))]
    [(Fits) unit])
  (match (git-collision-check (& builder.used) (& limits))
    [(Exceeds class) (Err (git-collision-error class))]
    [(Fits)
      (set! builder.limits limits)
      (Ok)]))

(define (git-collision-freeze [builder : GitCollisionBuilder]) : GitCollisionIndex
  (GitCollisionIndex builder))

;; The conceptual bit stream has a 1 marker before each byte, then its
;; eight bits (low bit first), and a 0 marker at the end. Nothing is encoded
;; into storage. This distinguishes a terminated key from every extension.
(define (git-collision-bit [input : (& str)] [width : i64] [bit : i64]) : bool
  (let
    [offset : i64 (/ bit 9)]
    [lane : i64 (% bit 9)]
    (and
      (< offset width)
      (or
        (= lane 0)
        (!=
          (bit-and
            (cast (string.string-ref input offset) : i64)
            (shl 1 (- lane 1)))
          0)))))

(define (git-collision-first-bit
  [input : (& str)]
  [width : i64]
  [stored : (& buffer.ByteBufBuilder)]
  [link : (& GitCollisionLink)]) : i64
  (let
    [common : i64 (git-collision-min width link.width)]
    (for [i (iterator.range 0 common)]
      (let
        [different : i64
          (bit-xor
            (cast (string.string-ref input i) : i64)
            (cast (array-ref stored.slots (+ link.start i)) : i64))]
        (when
          (!= different 0)
          (let
            [bit : i64 (+ (* i 9) 1)]
            (while (= (bit-and different 1) 0)
              (set! different (shr different 1))
              (+= bit 1))
            (return bit)))))
    (if (= width link.width)
      -1
      (* common 9))))

(defstruct GitCollisionProbe
  (leaf i64)
  (bit i64))

(define (git-collision-probe
  [builder : (& GitCollisionBuilder)]
  [parent : i64]
  [axis : i64]
  [input : (& str)]
  [width : i64]) : GitCollisionProbe
  (let
    [cursor : i64
      (array-ref (array-ref builder.nodes parent).links axis).children]
    (when (= cursor 0) (return (GitCollisionProbe 0 0)))
    (while (> cursor 0)
      (let
        [link : GitCollisionLink
          (array-ref (array-ref builder.nodes cursor).links axis)]
        ;; All leaves here agree through the query's terminator. The branch's
        ;; own leaf suffices to find the difference without walking a longer key.
        (when (> link.bit (* width 9)) (break))
        (set!
          cursor
          (if (git-collision-bit input width link.bit)
            link.one
            link.zero))))
    (let
      [leaf : i64
        (if (> cursor 0)
          cursor
          (- 0 cursor))]
      (GitCollisionProbe
        leaf
        (git-collision-first-bit
          input
          width
          (& builder.bytes)
          (& (array-ref (array-ref builder.nodes leaf).links axis)))))))

(define (git-collision-link!
  [nodes : (&mut (__tl_dyn-array GitCollisionNode))]
  [parent : i64]
  [node : i64]
  [axis : i64]
  [input : (& str)]
  [width : i64]
  [bit : i64]) : unit
  (let
    [cursor : i64 (array-ref (array-ref nodes parent).links axis).children]
    [previous : i64 0]
    [went-right : bool false]
    [target : i64 (- 0 node)]
    (unless
      (= cursor 0)
      (while (> cursor 0)
        (let
          [link : GitCollisionLink
            (array-ref (array-ref nodes cursor).links axis)]
          (when (>= link.bit bit) (break))
          (set! previous cursor)
          (set! went-right (git-collision-bit input width link.bit))
          (set!
            cursor
            (if went-right
              link.one
              link.zero))))
      (let
        [right : bool (git-collision-bit input width bit)]
        [link : GitCollisionLink (array-ref (array-ref nodes node).links axis)]
        (set! link.bit bit)
        (set!
          link.zero
          (if right
            cursor
            target))
        (set!
          link.one
          (if right
            target
            cursor))
        (set! (array-ref (array-ref nodes node).links axis) link))
      (set! target node))
    (if (= previous 0)
      (set! (array-ref (array-ref nodes parent).links axis).children target)
      (if went-right
        (set! (array-ref (array-ref nodes previous).links axis).one target)
        (set! (array-ref (array-ref nodes previous).links axis).zero target)))))

(define (git-collision-escape-byte!
  [text : (&mut GitCollisionContext)]
  [index : i64]
  [byte : i64]) : unit
  (let
    [start : i64 (* index 4)]
    (set! (array-ref text.escaped start) (cast 92 : u8))
    (set! (array-ref text.escaped (+ start 1)) (cast 120 : u8))
    (set!
      (array-ref text.escaped (+ start 2))
      (cast (string.string-ref (& git-collision-hex) (shr byte 4)) : u8))
    (set!
      (array-ref text.escaped (+ start 3))
      (cast (string.string-ref (& git-collision-hex) (bit-and byte 15)) : u8))))

(define (git-collision-context [width : i64]) : GitCollisionContext
  (let
    [text : GitCollisionContext
      (GitCollisionContext
        (* (git-collision-min 16 width) 4)
        (make-array u8 67))]
    (when
      (> width 16)
      (for [i (iterator.range 64 67)]
        (set! (array-ref text.escaped i) (cast 46 : u8)))
      (set! text.length 67))
    text))

(define (git-collision-context-before?
  [left : (& GitCollisionContext)]
  [right : (& GitCollisionContext)]) : bool
  (for [i (iterator.range 0 (git-collision-min left.length right.length))]
    (when
      (!= (array-ref left.escaped i) (array-ref right.escaped i))
      (return (< (array-ref left.escaped i) (array-ref right.escaped i)))))
  (<= left.length right.length))

(define (git-collision-conflict
  [builder : (& GitCollisionBuilder)]
  [prior : i64]
  [exact : (& str)]
  [class : GitCollisionClass]) : GitCollisionError
  (let
    [link : GitCollisionLink
      (array-ref (array-ref builder.nodes prior).links 0)]
    [width : i64 (string.string-length exact)]
    [left : GitCollisionContext (git-collision-context link.width)]
    [right : GitCollisionContext (git-collision-context width)]
    (for [i (iterator.range 0 (git-collision-min 16 link.width))]
      (git-collision-escape-byte!
        (&mut left)
        i
        (cast (array-ref builder.bytes.slots (+ link.start i)) : i64)))
    (for [i (iterator.range 0 (git-collision-min 16 width))]
      (git-collision-escape-byte!
        (&mut right)
        i
        (cast (string.string-ref exact i) : i64)))
    (if (git-collision-context-before? (& left) (& right))
      (GitCollisionError class left right)
      (GitCollisionError class right left))))

(define (git-collision-store!
  [bytes : (&mut buffer.ByteBufBuilder)]
  [input : (& str)]
  [width : i64]) : unit
  (for [i (iterator.range 0 width)]
    (set!
      (array-ref bytes.slots (+ bytes.len i))
      (cast (string.string-ref input i) : u8)))
  (+= bytes.len width))

(define (git-collision-grow-nodes!
  [slots : (&mut (__tl_dyn-array GitCollisionNode))]
  [live : i64]
  [capacity : i64]) : unit
  (when
    (> capacity (array-length slots))
    (let
      [nodes : (__tl_dyn-array GitCollisionNode)
        (__tl_make-array GitCollisionNode capacity)]
      (for [i (iterator.range 0 live)]
        (set! (array-ref nodes i) (array-ref slots i)))
      (set! (deref slots) nodes))))

;; Per insertion, charge at most two passes over the distinguishing bits and
;; one byte comparison and copy per byte, plus constant endpoint work.
(define (git-collision-input-work [bytes : i64]) : i64
  (git-collision-add 32 (git-collision-scale bytes 21)))

(define (git-collision-insert!
  [builder : (&mut GitCollisionBuilder)]
  [parent : GitCollisionParent]
  [exact : (& str)]
  [key : (& str)]
  [key-length : i64]
  [kind : GitCollisionKind]) : GitCollisionInsert
  (when
    (or
      (!= parent.builder-id builder.id)
      (< parent.node 0)
      (>= parent.node builder.used.nodes))
    (return (Err (git-collision-error (InvalidParent)))))
  (unless
    (array-ref builder.nodes parent.node).directory
    (return
      (Err (git-collision-conflict builder parent.node exact (ParentIsFile)))))
  (when
    (or (< key-length 0) (> key-length (string.string-length key)))
    (return (Err (git-collision-error (InvalidKeyLength)))))
  (let
    [exact-length : i64 (string.string-length exact)]
    [input-bytes : i64 (git-collision-add exact-length key-length)]
    [work : i64
      (git-collision-add
        builder.used.work
        (git-collision-input-work input-bytes))]
    (when (< work 0) (return (Err (git-collision-error (Overflow)))))
    (when
      (> work builder.limits.work)
      (return (Err (git-collision-error (WorkBudget)))))
    (let
      [name : GitCollisionProbe
        (git-collision-probe builder parent.node 0 exact exact-length)]
      [portable : GitCollisionProbe
        (git-collision-probe builder parent.node 1 key key-length)]
      [directory : bool
        (match kind
          [(Directory) true]
          [(File) false])]
      [prior : i64
        (if (= name.bit -1)
          name.leaf
          (if (= portable.bit -1)
            portable.leaf
            0))]
      (when
        (> prior 0)
        (return
          (Err
            (git-collision-conflict
              builder
              prior
              exact
              (cond
                [(!= directory (array-ref builder.nodes prior).directory)
                  (KindConflict)]
                [(= name.bit -1) (Duplicate)]
                [else (KeyAlias)])))))
      (let
        [id : i64 builder.used.nodes]
        [nodes : i64 (git-collision-add id 1)]
        [edges : i64 (git-collision-add builder.used.edges 1)]
        [exact-bytes : i64
          (git-collision-add builder.used.exact-bytes exact-length)]
        [key-bytes : i64 (git-collision-add builder.used.key-bytes key-length)]
        [start : i64 builder.bytes.len]
        [end : i64 (git-collision-add start input-bytes)]
        [old-nodes : i64 (array-length builder.nodes)]
        [old-bytes : i64 (buffer.byte-buf-builder-capacity (& builder.bytes))]
        [node-cap : i64 (git-collision-capacity old-nodes nodes)]
        [byte-cap : i64 (git-collision-capacity old-bytes end)]
        [node-growth : i64
          (if (= node-cap old-nodes)
            0
            (git-collision-scale node-cap git-collision-record-bytes))]
        [byte-growth : i64
          (if (= byte-cap old-bytes)
            0
            byte-cap)]
        [growth : i64
          (git-collision-add
            node-growth
            (git-collision-allocation-size byte-growth))]
        [allocation : i64
          (git-collision-add builder.used.allocation-bytes growth)]
        [node-copy : i64
          (if (= node-growth 0)
            0
            (git-collision-scale id git-collision-record-bytes))]
        [byte-copy : i64
          (if (= byte-growth 0)
            0
            start)]
        [total-work : i64
          (git-collision-add
            work
            (git-collision-add growth (git-collision-add node-copy byte-copy)))]
        (when
          (or
            (< nodes 0)
            (< edges 0)
            (< exact-bytes 0)
            (< key-bytes 0)
            (< end 0)
            (< allocation 0)
            (< total-work 0))
          (return (Err (git-collision-error (Overflow)))))
        (let
          [used : GitCollisionLimits
            (GitCollisionLimits
              nodes
              edges
              exact-bytes
              key-bytes
              allocation
              total-work)]
          (match (git-collision-check (& used) (& builder.limits))
            [(Exceeds class) (return (Err (git-collision-error class)))]
            [(Fits) unit])
          ;; Commit starts here. Capacity, ranges, and both splices have been validated.
          (git-collision-grow-nodes! (&mut builder.nodes) id node-cap)
          (buffer.byte-buf-builder-grow-to (&mut builder.bytes) byte-cap)
          (git-collision-store! (&mut builder.bytes) exact exact-length)
          (git-collision-store! (&mut builder.bytes) key key-length)
          (set! (array-ref builder.nodes id).directory directory)
          (set! (array-ref (array-ref builder.nodes id).links 0).start start)
          (set!
            (array-ref (array-ref builder.nodes id).links 0).width
            exact-length)
          (set!
            (array-ref (array-ref builder.nodes id).links 1).start
            (+ start exact-length))
          (set!
            (array-ref (array-ref builder.nodes id).links 1).width
            key-length)
          (git-collision-link!
            (&mut builder.nodes)
            parent.node
            id
            0
            exact
            exact-length
            name.bit)
          (git-collision-link!
            (&mut builder.nodes)
            parent.node
            id
            1
            key
            key-length
            portable.bit)
          (set! builder.used used)
          (if directory
            (DirectoryAdded (GitCollisionParent builder.id id))
            (FileAdded)))))))