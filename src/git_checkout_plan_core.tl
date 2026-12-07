;; Pure preflight of a single verified commit. Only successful traversal can
;; issue an opaque plan. Filesystem consumers walk indices and components.
(import git_object_core as git)
(import git_checkout_component_core as component)
(import git_checkout_collision_core as collision)
(import git_checkout_inventory_core as inventory)
(import stdlib.arena)
(import stdlib.clone)
(import stdlib.byte_buf_core as buffer)
(import stdlib.iterator)
(import stdlib.string)

(defstruct Limits
  (depth i64)
  (entries i64)
  (lookups i64)
  (tree-bytes i64)
  (blob-bytes i64)
  (total-blob-bytes i64)
  (component component.Limits)
  (path-bytes i64)
  (retained-name-bytes i64)
  (key-bytes i64)
  (frozen-bytes i64)
  (work i64))

(define (v1-limits) : Limits
  (Limits
    128
    100000
    100001
    67108864
    268435456
    2147483648
    (component.v1-limits)
    4096
    67108864
    134217728
    268435456
    512000000))

;; Scratch collision storage (geometric arrays, including retired capacities)
;; is independently bounded by this fixed ceiling.
(define collision-allocation-cap : i64
  805306368)

(defenum Parent
  (Root)
  (Directory i64))

(defstruct Entry
  (:opaque)
  (parent Parent)
  (path String)
  (component-name String)
  (depth i64)
  (id git.GitObjectId)
  (kind inventory.GitInventoryKind)
  (blob-length i64)
  (subtree-end i64))

(defstruct Usage
  (entries i64)
  (lookups i64)
  (tree-bytes i64)
  (blob-bytes i64)
  (retained-name-bytes i64)
  (collision-key-bytes i64)
  (collision-allocation-bytes i64)
  (frozen-bytes i64)
  (work i64)
  (inventory-bytes i64))

(defstruct Plan
  (commit git.GitObjectId (:opaque))
  (root git.GitObjectId (:opaque))
  (limits Limits (:opaque))
  (entries (__tl_dyn-array Entry) (:opaque))
  (usage Usage (:opaque))
  (inventory String (:opaque)))

(defenum ErrorClass
  (InvalidLimits)
  (InvalidBinding)
  (DepthLimit)
  (EntryLimit)
  (LookupLimit)
  (TreeByteLimit)
  (BlobByteLimit)
  (AggregateBlobLimit)
  (PathLimit)
  (RetainedNameLimit)
  (FrozenLimit)
  (WorkLimit)
  (MissingObject)
  (ObjectIdentity)
  (ObjectKind)
  (ObjectLength)
  (MalformedTree)
  (UnsupportedMode)
  (ActiveAncestor)
  (Component component.ComponentErrorKind i64)
  (Collision collision.GitCollisionError))

(defstruct Error
  (class ErrorClass)
  (entry-index i64)
  (depth i64)
  (object collision.GitCollisionContext)
  (component collision.GitCollisionContext))

(defenum ResultPlan
  (:must-use)
  (Ok Plan)
  (Err Error))

;; The lookup honors the supplied byte ceiling before constructing a record.
;; The planner still checks all metadata, actual length and content identity.
;; Lookup and digest are scoped readers. They may allocate their return value
;; in the active arena, and keep their mutable state in source-owned storage.
;; The planner calls both by name inside its arena scopes, so the checker
;; rejects a caller that passes one storing an allocation where it would
;; outlive an arena scope.
(defenum SourceResult
  (:must-use)
  (Object git.GitObjectRecord i64)
  (Missing)
  (OverLimit))

(define (plan-domain) : String
  (string.copy (& inventory.git-inventory-domain)))

(define plan-schema : i64
  inventory.git-inventory-schema)

(define (plan-commit [plan : (& owner Plan)]) : (& owner git.GitObjectId)
  (& plan.commit))

(define (plan-root [plan : (& owner Plan)]) : (& owner git.GitObjectId)
  (& plan.root))

(define (plan-limits [plan : (& owner Plan)]) : (& owner Limits)
  (& plan.limits))

(define (plan-usage [plan : (& owner Plan)]) : (& owner Usage)
  (& plan.usage))

(define (inventory-bytes [plan : (& owner Plan)]) : (& owner str)
  (& plan.inventory))

(define (entry [plan : (& owner Plan)] [index : i64]) : (& owner Entry)
  (& (array-ref plan.entries index)))

(define (entry-parent [row : (& owner Entry)]) : (& owner Parent)
  (& row.parent))

(define (entry-path [row : (& owner Entry)]) : (& owner str)
  (& row.path))

(define (entry-component [row : (& owner Entry)]) : (& owner str)
  (& row.component-name))

(define (entry-depth [row : (& Entry)]) : i64
  row.depth)

(define (entry-id [row : (& owner Entry)]) : (& owner git.GitObjectId)
  (& row.id))

(define (entry-kind [row : (& owner Entry)]) : (&
    owner
    inventory.GitInventoryKind)
  (& row.kind))

(define (entry-blob-length [row : (& Entry)]) : i64
  row.blob-length)

(define (entry-subtree-end [row : (& Entry)]) : i64
  row.subtree-end)

(define (limits-valid? [lim : (& Limits)]) : bool
  (let
    [v1 : Limits (v1-limits)]
    (and
      (component.within? lim.depth v1.depth)
      (component.within? lim.entries v1.entries)
      (component.within? lim.lookups v1.lookups)
      (component.within? lim.tree-bytes v1.tree-bytes)
      (component.within? lim.blob-bytes v1.blob-bytes)
      (component.within? lim.total-blob-bytes v1.total-blob-bytes)
      (component.within?
        lim.component.max-input-bytes
        v1.component.max-input-bytes)
      (component.within?
        lim.component.max-utf16-units
        v1.component.max-utf16-units)
      (component.within? lim.component.max-key-bytes v1.component.max-key-bytes)
      (component.within? lim.path-bytes v1.path-bytes)
      (component.within? lim.retained-name-bytes v1.retained-name-bytes)
      (component.within? lim.key-bytes v1.key-bytes)
      (component.within? lim.frozen-bytes v1.frozen-bytes)
      (component.within? lim.work v1.work))))

(define (escape-context [text : (& str)]) : collision.GitCollisionContext
  (let
    [size : i64 (string.string-length text)]
    [escaped : collision.GitCollisionContext
      (collision.git-collision-context size)]
    (for [i (iterator.range 0 (collision.git-collision-min 16 size))]
      (collision.git-collision-escape-byte!
        (&mut escaped)
        i
        (git.git-object-byte text i)))
    escaped))

(define (plan-error
  [class : ErrorClass]
  [index : i64]
  [depth : i64]
  [id : (& str)]
  [name : (& str)]) : Error
  (Error class index depth (escape-context id) (escape-context name)))

(defstruct Location
  (:opaque)
  (index i64)
  (depth i64)
  (id git.GitObjectId)
  (name String))

;; A borrowed linked chain comes from live recursion frames. The root is
;; index -1 internally and has no row, name, or relative path.
(defstruct Position
  (:opaque)
  (location Location)
  (path String))

(defstruct Builder
  (:opaque)
  (arena arena.Arena (:opaque))
  (limits Limits (:opaque))
  (usage Usage (:opaque))
  (rows (__tl_dyn-array (__tl_dyn-array Entry)) (:opaque))
  (index collision.GitCollisionBuilder (:opaque))
  (error Error (:opaque)))

(define (record-error!
  [build : (&mut Builder)]
  [at : (& Location)]
  [class : ErrorClass]) : unit
  (set!
    build.error
    (plan-error class at.index at.depth (& at.id.binary) (& at.name))))

(define (fail [build : (&mut Builder)] [at : (& Location)] [class : ErrorClass]) : bool
  (record-error! build at class)
  false)

(define (reserve-work!
  [build : (&mut Builder)]
  [at : (& Location)]
  [amount : i64]) : bool
  (let
    [remaining : i64 (- build.limits.work build.usage.work)]
    (when
      (or (< amount 0) (> amount remaining))
      (return (fail build at (WorkLimit))))
    (+= build.usage.work amount)
    true))

(define (preflight-lookup! [build : (&mut Builder)] [at : (& Location)]) : bool
  (when
    (>= build.usage.lookups build.limits.lookups)
    (return (fail build at (LookupLimit))))
  (unless (reserve-work! build at 1) (return false))
  (+= build.usage.lookups 1)
  true)

(define (object-format [id : (& git.GitObjectId)]) : git.GitObjectFormat
  (match (& id.format)
    [(Sha1) (git.Sha1)]
    [(Sha256) (git.Sha256)]))

(defenum CheckedObject
  (:must-use)
  (Verified String)
  (Invalid ErrorClass))

;; Check one lookup result for `id` against its kind and byte ceiling.
(define (check-found
  [id : (& git.GitObjectId)]
  [kind : git.GitObjectKind]
  [found : SourceResult]
  [ceiling : i64]
  [limit-error : ErrorClass]) : CheckedObject
  (match found
    [(Missing) (Invalid (MissingObject))]
    [(OverLimit) (Invalid limit-error)]
    [(Object record declared)
      (let
        [actual : i64 (string.string-length (& record.content))]
        (unless
          (git.git-object-record-id-matches? (object-format id) id (& record))
          (return (Invalid (ObjectIdentity))))
        (unless
          (match (& record.kind)
            [(Tree)
              (match kind
                [(Tree) true]
                [_ false])]
            [(Blob)
              (match kind
                [(Blob) true]
                [_ false])]
            [_ false])
          (return (Invalid (ObjectKind))))
        (when
          (or (< declared 0) (!= declared actual))
          (return (Invalid (ObjectLength))))
        (when (> actual ceiling) (return (Invalid limit-error)))
        (Verified record.content))]))

;; True when raw digest bytes name `id`.
(define (digest-names? [id : (& git.GitObjectId)] [output : (& str)]) : bool
  (match (git.git-object-id-from-binary (object-format id) output)
    [(Ok actual) (string.eq (& actual.hex) (& id.hex))]
    [(Err _) false]))

(define (blob-length-in-scope
  [build : (&mut Builder)]
  [at : (& Location)]
  [object : CheckedObject]
  [output : (& str)]) : i64
  (match object
    [(Invalid class)
      (record-error! build at class)
      -1]
    [(Verified content)
      (unless
        (digest-names? (& at.id) output)
        (record-error! build at (ObjectIdentity))
        (return -1))
      (let
        [size : i64 (string.string-length (& content))]
        (+= build.usage.blob-bytes size)
        size)]))

(define (scoped-blob-length!
  [build : (&mut Builder)]
  [at : (& Location)]
  [lookup : (-> String i64 SourceResult)]
  [digest : (-> String String)]) : i64
  (with-scratch
    ;; The caller's callbacks run here by name, outside `unsafe`. The frame
    ;; exports only the size and a fixed-size error, if any.
    (let
      [remaining : i64 (- build.limits.total-blob-bytes build.usage.blob-bytes)]
      [ceiling : i64
        (collision.git-collision-min build.limits.blob-bytes remaining)]
      [object : CheckedObject
        (check-found
          (& at.id)
          (git.Blob)
          (lookup (string.copy (& at.id.hex)) ceiling)
          ceiling
          (if (< remaining build.limits.blob-bytes)
            (AggregateBlobLimit)
            (BlobByteLimit)))]
      [output : String
        (match (& object)
          [(Verified content)
            (digest (git.git-object-preimage (git.Blob) (& content)))]
          [(Invalid _) ""])]
      ;; Unchecked only for the accounting stores through `build`.
      (unsafe
        (blob-length-in-scope build at object (& output))))))

;; The materializer looks up a fresh object inside its write scope with the
;; row's ID and planned length as the ceiling, and passes the result here.
;; Content is returned only after checking the original planned length and ID.
(defenum ResultBlob
  (:must-use)
  (Ok String)
  (Err ErrorClass))

(define (verify-planned-blob
  [row : (& Entry)]
  [found : SourceResult]
  [digest : (-> String String)]) : ResultBlob
  (when
    (= (inventory.git-inventory-kind-tag (& row.kind)) 1)
    (return (Err (ObjectKind))))
  (match (check-found
    (& row.id)
    (git.Blob)
    found
    row.blob-length
    (ObjectLength))
    [(Invalid class) (Err class)]
    [(Verified content)
      (cond
        [(!= (string.string-length (& content)) row.blob-length)
          (Err (ObjectLength))]
        [(git.git-object-record-digest-matches?
            (object-format (& row.id))
            (& row.id)
            (git.Blob)
            (& content)
            digest)
          (Ok content)]
        [else (Err (ObjectIdentity))])]))

(define entry-bytes : i64
  (comptime (size-of (type Entry))))

(define (id-allocation [width : i64]) : i64
  (+
    (collision.git-collision-allocation-size width)
    (collision.git-collision-allocation-size (* width 2))))

(define (reserve-entry!
  [build : (&mut Builder)]
  [at : (& Location)]
  [name-size : i64]
  [path-size : i64]
  [directory : bool]) : bool
  (let
    [width : i64 (git.git-object-id-bytes (object-format (& at.id)))]
    [record : i64
      (inventory.git-inventory-record-size width path-size directory)]
    [names : i64 (+ name-size path-size)]
    [stream-size : i64 (+ build.usage.inventory-bytes record)]
    [aligned-growth : i64
      (-
        (collision.git-collision-allocation-size stream-size)
        (collision.git-collision-allocation-size build.usage.inventory-bytes))]
    [growth : i64
      (+
        (+ entry-bytes (id-allocation width))
        (+
          (collision.git-collision-allocation-size name-size)
          (+ (collision.git-collision-allocation-size path-size) aligned-growth)))]
    (when
      (>
        names
        (- build.limits.retained-name-bytes build.usage.retained-name-bytes))
      (return (fail build at (RetainedNameLimit))))
    (when
      (> growth (- build.limits.frozen-bytes build.usage.frozen-bytes))
      (return (fail build at (FrozenLimit))))
    (unless
      (reserve-work!
        build
        at
        (+ (+ 1 (* 4 name-size)) (+ (* 4 path-size) record)))
      (return false))
    (+= build.usage.retained-name-bytes names)
    (+= build.usage.frozen-bytes growth)
    (set! build.usage.inventory-bytes stream-size)
    true))

(define (add-collision!
  [build : (&mut Builder)]
  [parent : collision.GitCollisionParent]
  [admitted : (& component.Component)]
  [directory : bool]) : collision.GitCollisionInsert
  (in-arena
    build.arena
    (let
      [used : collision.GitCollisionLimits
        (collision.git-collision-usage (& build.index))]
      [headroom : i64 (- build.limits.work build.usage.work)]
      ;; Planner work grows monotonically, and collision work has its own meter.
      [limit : collision.GitCollisionLimits
        (collision.GitCollisionLimits
          (+ build.limits.entries 1)
          build.limits.entries
          build.limits.retained-name-bytes
          build.limits.key-bytes
          collision-allocation-cap
          (+ used.work headroom))]
      (match (collision.git-collision-tighten! (&mut build.index) limit)
        [(Err issue) (return (Err issue))]
        [(Ok) unit])
      (let
        [answer : collision.GitCollisionInsert
          (collision.git-collision-insert!
            (&mut build.index)
            parent
            (component.original admitted)
            (component.key admitted)
            (component.key-size admitted)
            (if directory
              (collision.Directory)
              (collision.File)))]
        (+=
          build.usage.work
          (- (collision.git-collision-usage (& build.index)).work used.work))
        answer))))

(define row-chunk-size : i64
  128)

(define (row-chunk [index : i64]) : i64
  (/ index row-chunk-size))

(define (row-offset [index : i64]) : i64
  (% index row-chunk-size))

(define (builder-row [build : (& owner Builder)] [index : i64]) : (&
    owner
    Entry)
  (& (array-ref (array-ref build.rows (row-chunk index)) (row-offset index))))

(define (store-entry-in-scratch!
  [build : (&mut Builder)]
  [at : (& Location)]
  [parent : (& Position)]
  [component-name : (& str)]
  [kind : inventory.GitInventoryKind]
  [blob-length : i64]
  [part-start : i64]) : unit
  (let
    [chunk : i64 (row-chunk at.index)]
    [offset : i64 (row-offset at.index)]
    (when
      (= offset 0)
      (set!
        (array-ref build.rows chunk)
        (__tl_make-array
          Entry
          (collision.git-collision-min
            row-chunk-size
            (- build.limits.entries at.index)))))
    (set!
      (array-ref (array-ref build.rows chunk) offset)
      (Entry
        (if (< parent.location.index 0)
          (Root)
          (Directory parent.location.index))
        (if (= part-start 0)
          (string.copy component-name)
          (string.concat3-borrowed (& parent.path) "/" component-name))
        (string.copy component-name)
        at.depth
        (git.git-object-id-copy (object-format (& at.id)) (& at.id))
        kind
        blob-length
        -1))
    (+= build.usage.entries 1)))

;; Track the active ancestors in a fixed depth array of raw IDs. Only slots
;; above the current frame participate, so siblings may share a verified tree.
(define (visit-tree
  [build : (&mut Builder)]
  [current : (& position Position)]
  [handle : collision.GitCollisionParent]
  [active : (&mut (Array git.GitObjectId 129))]
  [lookup : (-> String i64 SourceResult)]
  [digest : (-> String String)]) : bool
  (let
    [at : (& position Location) (& current.location)]
    [width : i64 (git.git-object-id-bytes (object-format (& at.id)))]
    (unless (reserve-work! build at (* width at.depth)) (return false))
    (for [i (iterator.range 0 at.depth)]
      (when
        (string.eq (& (array-ref active i).binary) (& at.id.binary))
        (return (fail build at (ActiveAncestor)))))
    (unless (preflight-lookup! build at) (return false))
    (in-arena
      build.arena
      (set!
        (array-ref active at.depth)
        (git.git-object-id-copy (object-format (& at.id)) (& at.id))))
    (with-scratch
      ;; Tree decoding has local storage. All retained rows and index
      ;; allocations explicitly target build.arena. The caller's callbacks
      ;; run here by name, outside `unsafe`.
      (let
        [tree-room : i64 (- build.limits.tree-bytes build.usage.tree-bytes)]
        [work-room : i64 (/ (- build.limits.work build.usage.work) 16)]
        [ceiling : i64 (collision.git-collision-min tree-room work-room)]
        [object : CheckedObject
          (check-found
            (& at.id)
            (git.Tree)
            (lookup (string.copy (& at.id.hex)) ceiling)
            ceiling
            (if (< work-room tree-room)
              (WorkLimit)
              (TreeByteLimit)))]
        [output : String
          (match (& object)
            [(Verified content)
              (digest (git.git-object-preimage (git.Tree) (& content)))]
            [(Invalid _) ""])]
        ;; Unchecked only for the row and index stores through `build`.
        (unsafe
          (read-tree!
            build
            current
            handle
            active
            object
            (& output)
            ceiling
            lookup
            digest))))))

(define (read-tree!
  [build : (&mut Builder)]
  [current : (& position Position)]
  [handle : collision.GitCollisionParent]
  [active : (&mut (Array git.GitObjectId 129))]
  [object : CheckedObject]
  [output : (& str)]
  [ceiling : i64]
  [lookup : (-> String i64 SourceResult)]
  [digest : (-> String String)]) : bool
  (let
    [at : (& position Location) (& current.location)]
    (match object
      [(Invalid class) (fail build at class)]
      [(Verified content)
        (let
          [size : i64 (string.string-length (& content))]
          [available : i64 (- build.limits.entries build.usage.entries)]
          (unless (reserve-work! build at (* 16 size)) (return false))
          (+= build.usage.tree-bytes size)
          (unless
            (digest-names? (& at.id) output)
            (return (fail build at (ObjectIdentity))))
          (match (git.git-object-decode-tree
            (object-format (& at.id))
            (& content)
            (& (git.GitObjectLimits ceiling 0 available (* 2 available) 0 0 0)))
            [(Err reason)
              (fail
                build
                at
                (cond
                  [(string.eq
                      (& reason)
                      "git object: tree entry limit exceeded")
                    (EntryLimit)]
                  [(string.eq (& reason) "git object: unsupported tree mode")
                    (UnsupportedMode)]
                  [else (MalformedTree)]))]
            [(Ok tree)
              (for [i (iterator.range 0 (array-length tree.entries))]
                (unless
                  (with-arena
                    child-scope
                    ;; The entry frame exports no references to its own
                    ;; path, admitted key, object record, or decoded subtree.
                    ;; Unchecked only for the row and index stores through
                    ;; `build`; the callbacks are checked where they run.
                    (unsafe
                      (visit-entry
                        build
                        current
                        handle
                        active
                        lookup
                        digest
                        (& (array-ref tree.entries i)))))
                  (return false)))
              (when
                (>= at.index 0)
                (set!
                  (array-ref
                    (array-ref build.rows (row-chunk at.index))
                    (row-offset at.index)).subtree-end
                  build.usage.entries))
              true]))])))

(define (path-copy-at [build : (& storage Builder)] [index : i64]) : String
  (let
    [row : (& storage Entry) (builder-row build index)]
    (string.copy (& row.path))))

(define (visit-entry
  [build : (&mut Builder)]
  [parent : (& Position)]
  [parent-handle : collision.GitCollisionParent]
  [active : (&mut (Array git.GitObjectId 129))]
  [lookup : (-> String i64 SourceResult)]
  [digest : (-> String String)]
  [child : (& git.GitTreeEntry)]) : bool
  (let
    [name-size : i64 (string.string-length (& child.name))]
    [at : Location
      (Location
        build.usage.entries
        (+ parent.location.depth 1)
        (git.git-object-id-copy (object-format (& child.id)) (& child.id))
        (string.substring
          (& child.name)
          0
          (collision.git-collision-min 17 name-size)))]
    [parent-size : i64 (string.string-length (& parent.path))]
    [part-start : i64
      (if (= parent-size 0)
        0
        (+ parent-size 1))]
    (when
      (> at.depth build.limits.depth)
      (return (fail build (& at) (DepthLimit))))
    (when
      (>= at.index build.limits.entries)
      (return (fail build (& at) (EntryLimit))))
    (when
      (< (- build.limits.path-bytes part-start) name-size)
      (return (fail build (& at) (PathLimit))))
    (let
      [kind : inventory.GitInventoryKind
        (match (& child.kind)
          [(Tree) (inventory.Directory)]
          [(Regular) (inventory.Regular)]
          [(Executable) (inventory.Executable)]
          [_ (return (fail build (& at) (UnsupportedMode)))])]
      [directory : bool (= (inventory.git-inventory-kind-tag (& kind)) 1)]
      (unless
        (reserve-entry!
          build
          (& at)
          name-size
          (+ part-start name-size)
          directory)
        (return false))
      (let
        [inserted : collision.GitCollisionInsert
          (match (component.admit
            (& child.name)
            (component.Limits
              build.limits.component.max-input-bytes
              build.limits.component.max-utf16-units
              build.limits.component.max-key-bytes))
            [(Rejected issue)
              (return (fail build (& at) (Component issue.kind issue.offset)))]
            [(Admitted admitted)
              (add-collision! build parent-handle (& admitted) directory)])]
        [length : i64
          (match inserted
            [(Err issue) (return (fail build (& at) (Collision issue)))]
            [(DirectoryAdded _) 0]
            [(FileAdded)
              (if (preflight-lookup! build (& at))
                (scoped-blob-length! build (& at) lookup digest)
                -1)])]
        (when (< length 0) (return false))
        (in-arena
          build.arena
          (store-entry-in-scratch!
            build
            (& at)
            parent
            (& child.name)
            kind
            length
            part-start))
        (match inserted
          [(DirectoryAdded handle)
            (let
              [path : String (path-copy-at build at.index)]
              [next : Position (Position at path)]
              (visit-tree build (& next) handle active lookup digest))]
          [_ true])))))

(define (copy-kind [row : (& Entry)]) : inventory.GitInventoryKind
  (match (& row.kind)
    [(Directory) (inventory.Directory)]
    [(Regular) (inventory.Regular)]
    [(Executable) (inventory.Executable)]))

(define (copy-entry [row : (& Entry)]) : Entry
  (Entry
    (match (& row.parent)
      [(Root) (Root)]
      [(Directory n) (Directory n)])
    (string.copy (& row.path))
    (string.copy (& row.component-name))
    row.depth
    (git.git-object-id-copy (object-format (& row.id)) (& row.id))
    (copy-kind row)
    row.blob-length
    row.subtree-end))

(define (copy-limits [lim : (& Limits)]) : Limits
  (Limits
    lim.depth
    lim.entries
    lim.lookups
    lim.tree-bytes
    lim.blob-bytes
    lim.total-blob-bytes
    (component.Limits
      lim.component.max-input-bytes
      lim.component.max-utf16-units
      lim.component.max-key-bytes)
    lim.path-bytes
    lim.retained-name-bytes
    lim.key-bytes
    lim.frozen-bytes
    lim.work))

(define (copy-usage [used : (& Usage)]) : Usage
  (Usage
    used.entries
    used.lookups
    used.tree-bytes
    used.blob-bytes
    used.retained-name-bytes
    used.collision-key-bytes
    used.collision-allocation-bytes
    used.frozen-bytes
    used.work
    used.inventory-bytes))

(define (write-inventory
  [verified : (& binding git.GitVerifiedCommit)]
  [build : (& storage Builder)]) : String
  (let
    [commit : (& binding git.GitObjectId) (git.git-verified-commit-id verified)]
    [root : (& binding git.GitObjectId) (git.git-verified-commit-tree verified)]
    [out : buffer.ByteBufBuilder
      (buffer.byte-buf-builder-with-capacity build.usage.inventory-bytes)]
    (inventory.git-inventory-write-header!
      (&mut out)
      (& commit.format)
      (& commit.binary)
      (& root.binary)
      build.usage.entries
      build.usage.blob-bytes)
    (for [i (iterator.range 0 build.usage.entries)]
      (let
        [row : (& storage Entry) (builder-row build i)]
        (inventory.git-inventory-write-record!
          (&mut out)
          (& row.kind)
          (& row.path)
          (& row.id.binary)
          row.blob-length)))
    (buffer.byte-buf-builder-finish-string (& out))))

(define (binding-valid?
  [commit : (& git.GitObjectId)]
  [root : (& git.GitObjectId)]) : bool
  (and
    (git.git-object-id-valid? (object-format commit) commit)
    (git.git-object-id-valid? (object-format commit) root)))

(define (copy-rows [build : (& storage Builder)]) : (__tl_dyn-array Entry)
  (let
    [rows : (__tl_dyn-array Entry) (__tl_make-array Entry build.usage.entries)]
    (for [i (iterator.range 0 build.usage.entries)]
      (set! (array-ref rows i) (copy-entry (builder-row build i))))
    rows))

(define (init-row-chunks! [build : (&mut Builder)]) : unit
  (set!
    build.rows
    (__tl_make-array
      (__tl_dyn-array Entry)
      (row-chunk (+ build.limits.entries 127)))))

(define (new-index [lim : (& Limits)]) : collision.GitCollisionStart
  (collision.git-collision-new
    (collision.GitCollisionLimits
      (+ lim.entries 1)
      lim.entries
      lim.retained-name-bytes
      lim.key-bytes
      collision-allocation-cap
      lim.work)))

(define (traverse-root!
  [build : (&mut Builder)]
  [root : (& git.GitObjectId)]
  [lookup : (-> String i64 SourceResult)]
  [digest : (-> String String)]) : bool
  (let
    [handle : collision.GitCollisionParent
      (collision.git-collision-root (& build.index))]
    [top : Position
      (in-arena
        build.arena
        (Position
          (Location -1 0 (git.git-object-id-copy (object-format root) root) "")
          ""))]
    [active : (Array git.GitObjectId 129) (make-array git.GitObjectId 129)]
    (in-arena build.arena (init-row-chunks! build))
    (visit-tree build (& top) handle (&mut active) lookup digest)))

(define (build-plan
  [verified : (& binding git.GitVerifiedCommit)]
  [lim : Limits]
  [lookup : (-> String i64 SourceResult)]
  [digest : (-> String String)]) : ResultPlan
  (let
    [commit : (& binding git.GitObjectId) (git.git-verified-commit-id verified)]
    [root : (& binding git.GitObjectId) (git.git-verified-commit-tree verified)]
    (unless
      (limits-valid? (& lim))
      (return (Err (plan-error (InvalidLimits) -1 0 "" ""))))
    (unless
      (with-arena validation-scope (binding-valid? commit root))
      (return (Err (plan-error (InvalidBinding) -1 0 "" ""))))
    (let
      [width : i64 (git.git-object-id-bytes (object-format commit))]
      [size : i64 (inventory.git-inventory-header-size width)]
      [frozen : i64
        (+
          (* 2 (id-allocation width))
          (collision.git-collision-allocation-size size))]
      (when
        (> frozen lim.frozen-bytes)
        (return (Err (plan-error (FrozenLimit) -1 0 (& root.binary) ""))))
      (when
        (> size lim.work)
        (return (Err (plan-error (WorkLimit) -1 0 (& root.binary) ""))))
      (let
        [scratch : arena.Arena (arena.make)]
        [result : ResultPlan
          (match (in-arena scratch (new-index (& lim)))
            [(Err issue)
              (Err
                (plan-error
                  (Collision (clone.deep issue))
                  -1
                  0
                  (& root.binary)
                  ""))]
            [(Ok index)
              (let
                [initial : Error (plan-error (InvalidBinding) -1 0 "" "")]
                [build : Builder
                  (in-arena
                    scratch
                    (Builder
                      (arena.current)
                      lim
                      (Usage 0 0 0 0 0 0 0 frozen size size)
                      (__tl_make-array (__tl_dyn-array Entry) 0)
                      index
                      initial))]
                (if (traverse-root! (&mut build) root lookup digest)
                  (let
                    [used : collision.GitCollisionLimits
                      (collision.git-collision-usage (& build.index))]
                    [encoded : String
                      (in-arena scratch (write-inventory verified (& build)))]
                    (set! build.usage.collision-key-bytes used.key-bytes)
                    (set!
                      build.usage.collision-allocation-bytes
                      used.allocation-bytes)
                    (Ok
                      (Plan
                        (git.git-object-id-copy (object-format commit) commit)
                        (git.git-object-id-copy (object-format root) root)
                        (copy-limits (& build.limits))
                        (copy-rows (& build))
                        (copy-usage (& build.usage))
                        (string.copy (& encoded)))))
                  (Err (clone.deep build.error))))])]
        (arena.destroy-safe! scratch)
        result))))