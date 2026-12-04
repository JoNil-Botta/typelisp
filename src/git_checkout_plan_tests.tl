(import git_object_core as git)
(import git_checkout_plan_core as plan)
(import git_checkout_collision_core as collision)
(import git_checkout_inventory_core as inventory)
(import git_checkout_inventory_tests as golden)
(import stdlib.byte_buf_core as buffer)
(import stdlib.iterator)
(import stdlib.arena)
(import stdlib.io)
(import stdlib.string)

(defstruct FixtureObject
  (kind git.GitObjectKind)
  (content String)
  (id git.GitObjectId))

(define (check [condition : bool] [message : String]) : unit
  (unless condition (io.panic message)))

(define (copy-format [id : (& git.GitObjectId)]) : git.GitObjectFormat
  (match (& id.format)
    [(Sha1) (git.Sha1)]
    [(Sha256) (git.Sha256)]))

(define (copy-kind [record : (& FixtureObject)]) : git.GitObjectKind
  (match (& record.kind)
    [(Blob) (git.Blob)]
    [(Tree) (git.Tree)]
    [(Commit) (git.Commit)]
    [(Tag) (git.Tag)]))

(define (fixture-id [format : git.GitObjectFormat] [start : i64]) : git.GitObjectId
  (let
    [out : buffer.ByteBufBuilder (buffer.byte-buf-builder-new)]
    (for [i (iterator.range 0 (git.git-object-id-bytes format))]
      (buffer.byte-buf-builder-push (&mut out) (cast (+ i start) : u8)))
    (match (git.git-object-id-from-binary
      format
      (& (buffer.byte-buf-builder-finish-string (& out))))
      [(Ok id) id]
      [(Err reason) (io.panic reason)])))

(define (tree-item!
  [out : (&mut buffer.ByteBufBuilder)]
  [mode : String]
  [name : String]
  [id : (& git.GitObjectId)]) : unit
  (buffer.byte-buf-builder-append-string out mode)
  (buffer.byte-buf-builder-push out (cast 32 : u8))
  (buffer.byte-buf-builder-append-string out name)
  (buffer.byte-buf-builder-push out (cast 0 : u8))
  (buffer.byte-buf-builder-append-string out (string.copy (& id.binary))))

(define (one-tree [mode : String] [name : String] [id : (& git.GitObjectId)]) : String
  (let
    [out : buffer.ByteBufBuilder (buffer.byte-buf-builder-new)]
    (tree-item! (&mut out) mode name id)
    (buffer.byte-buf-builder-finish-string (& out))))

(define (commit-content [tree : (& git.GitObjectId)]) : String
  (string.concat3-borrowed
    "tree "
    (& tree.hex)
    "\nauthor Example <a@b> 0 +0000\ncommitter Example <a@b> 0 +0000\n\nfixture\n"))

(define (record-copy [record : (& FixtureObject)]) : git.GitObjectRecord
  (git.GitObjectRecord
    (git.git-object-id-copy (copy-format (& record.id)) (& record.id))
    (copy-kind record)
    (string.copy (& record.content))))

;; This finite oracle issues the shared codec fixture IDs for exact Git
;; preimages. It also permits an artificial graph cycle without a hash collision.
(define (fixture-digest [format : git.GitObjectFormat] [profile : i64]) : (->
    String
    String)
  (lambda ([preimage : String]) : String
    (let
      [records : (__tl_dyn-array FixtureObject) (fixture format profile)]
      [space : i64 (git.git-object-find-byte (& preimage) 0 32)]
      [nul : i64 (git.git-object-find-byte (& preimage) 0 0)]
      [total : i64 (string.string-length (& preimage))]
      (when (or (< space 0) (< nul space)) (return ""))
      (let
        [kind (string.slice-view (& preimage) 0 space)]
        [size (string.slice-view (& preimage) (+ space 1) (- nul (+ space 1)))]
        [payload (string.slice-view (& preimage) (+ nul 1) (- total (+ nul 1)))]
        [actual-size : String
          (string.int->string (string.string-length payload))]
        (for [i (iterator.range 0 (array-length records))]
          (let
            [record : (& records FixtureObject) (& (array-ref records i))]
            [actual-kind : String (git.git-object-kind-name (copy-kind record))]
            (when
              (and
                (string.eq kind (& actual-kind))
                (string.eq size (& actual-size))
                (string.eq payload (& record.content)))
              (return (string.copy (& record.id.binary))))))
        ""))))

(define (fixture-lookup [format : git.GitObjectFormat] [profile : i64]) : (->
    String
    git.ResultGitObjectRecord)
  (lambda ([hex : String]) : git.ResultGitObjectRecord
    (let
      [records : (__tl_dyn-array FixtureObject) (fixture format profile)]
      (for [i (iterator.range 0 (array-length records))]
        (let
          [record : (& records FixtureObject) (& (array-ref records i))]
          (when
            (string.eq (& hex) (& record.id.hex))
            (return (Ok (record-copy record))))))
      (Missing))))

(defstruct Source
  (lookup (-> String i64 plan.SourceResult))
  (digest (-> String String)))

(define (build-plan
  [commit : (& git.GitVerifiedCommit)]
  [limits : plan.Limits]
  [source : (& Source)]) : plan.ResultPlan
  (plan.build-plan commit limits source.lookup source.digest))

(define (fixture-source
  [lookup : (-> String git.ResultGitObjectRecord)]
  [digest : (-> String String)]) : Source
  (Source
    (lambda ([hex : String] [limit : i64]) : plan.SourceResult
      (match (lookup hex)
        [(Missing) (Missing)]
        [(Ok record)
          (let
            [size : i64 (string.string-length (& record.content))]
            (if (> size limit)
              (OverLimit)
              (Object record size)))]))
    digest))

(define (resolve
  [commit : (& git.GitObjectId)]
  [lookup : (-> String git.ResultGitObjectRecord)]
  [digest : (-> String String)]) : git.GitVerifiedCommit
  (let
    [format : git.GitObjectFormat (copy-format commit)]
    [refs : (__tl_dyn-array git.GitAdvertisedRef)
      (__tl_make-array git.GitAdvertisedRef 1)]
    (set!
      (array-ref refs 0)
      (git.GitAdvertisedRef
        "HEAD"
        (git.git-object-id-copy format commit)
        false
        ""
        (git.Absent)))
    (match (git.git-object-resolve-verified-commit
      format
      (git.ExactId (string.copy (& commit.hex)))
      (& refs)
      (& (git.GitObjectLimits 4096 10 0 0 1 0 1))
      lookup
      digest)
      [(Err reason) (io.panic reason)]
      [(Ok verified) verified])))

(define (plain-content) : String
  (let
    [out : buffer.ByteBufBuilder (buffer.byte-buf-builder-with-capacity 258)]
    (for [_ (iterator.range 0 257)]
      (buffer.byte-buf-builder-push (&mut out) (cast 120 : u8)))
    (buffer.byte-buf-builder-push (&mut out) (cast 121 : u8))
    (buffer.byte-buf-builder-finish-string (& out))))

(define (single-octet [value : u8]) : String
  (let
    [out : buffer.ByteBufBuilder (buffer.byte-buf-builder-with-capacity 1)]
    (buffer.byte-buf-builder-push (&mut out) value)
    (buffer.byte-buf-builder-finish-string (& out))))

(define (chain-fixture [depth : i64]) : (__tl_dyn-array FixtureObject)
  (let
    [format : git.GitObjectFormat (git.Sha1)]
    [records : (__tl_dyn-array FixtureObject)
      (__tl_make-array FixtureObject (+ depth 2))]
    [root : git.GitObjectId (fixture-id format 32)]
    (set!
      (array-ref records 0)
      (FixtureObject
        (git.Commit)
        (commit-content (& root))
        (fixture-id format 0)))
    (for [d (iterator.range 0 (+ depth 1))]
      (let
        [next : git.GitObjectId (fixture-id format (+ d 33))]
        (set!
          (array-ref records (+ d 1))
          (FixtureObject
            (git.Tree)
            (if (= d depth)
              ""
              (one-tree "40000" "d" (& next)))
            (fixture-id format (+ d 32))))))
    records))

(define (fixture [format : git.GitObjectFormat] [profile : i64]) : (__tl_dyn-array
    FixtureObject)
  (when (>= profile 128) (return (chain-fixture profile)))
  (let
    [records : (__tl_dyn-array FixtureObject) (__tl_make-array FixtureObject 5)]
    [root : git.GitObjectId (fixture-id format 32)]
    [dir : git.GitObjectId (fixture-id format 64)]
    [plain : git.GitObjectId (fixture-id format 96)]
    [run : git.GitObjectId (fixture-id format 128)]
    [out : buffer.ByteBufBuilder (buffer.byte-buf-builder-new)]
    (match profile
      [1
        (tree-item! (&mut out) "40000" "dir" (& dir))
        (tree-item! (&mut out) "100755" "run" (& run))]
      [2
        (tree-item! (&mut out) "40000" "dir" (& dir))
        (tree-item! (&mut out) "40000" "other" (& dir))
        (tree-item! (&mut out) "100755" "run" (& run))]
      [3 (tree-item! (&mut out) "40000" "back" (& root))]
      [4
        (tree-item! (&mut out) "100644" "A" (& plain))
        (tree-item! (&mut out) "100644" "a" (& plain))]
      [5 (tree-item! (&mut out) "120000" "link" (& plain))]
      [6 (tree-item! (&mut out) "160000" "submodule" (& plain))]
      [7 (tree-item! (&mut out) "100664" "legacy" (& plain))]
      [8 (tree-item! (&mut out) "100644" ".git" (& plain))]
      [9 (tree-item! (&mut out) "100644" "CON.txt" (& plain))]
      [10 (tree-item! (&mut out) "100644" ".." (& plain))]
      [11 (tree-item! (&mut out) "100644" "trail." (& plain))]
      [12 (tree-item! (&mut out) "100644" "stream:alternate" (& plain))]
      [13
        (tree-item!
          (&mut out)
          "100644"
          (single-octet (cast 255 : u8))
          (& plain))]
      [14 (tree-item! (&mut out) "100644" "͸" (& plain))]
      [15 (tree-item! (&mut out) "100644" "﷐" (& plain))]
      [16 (tree-item! (&mut out) "100644" "．ＧＩＴ" (& plain))]
      [17 (tree-item! (&mut out) "100644" "a/b" (& plain))]
      [18
        (tree-item! (&mut out) "100644" "A" (& plain))
        (tree-item! (&mut out) "40000" "a" (& dir))]
      [19
        (tree-item! (&mut out) "100644" "a" (& plain))
        (tree-item! (&mut out) "40000" "a" (& dir))]
      [20
        (tree-item! (&mut out) "100644" "­" (& plain))
        (tree-item! (&mut out) "100644" "／＼：" (& plain))]
      [21 (tree-item! (&mut out) "100644" "ﷺ" (& plain))]
      [_ unit])
    (set!
      (array-ref records 0)
      (FixtureObject
        (git.Commit)
        (commit-content (& root))
        (fixture-id format 0)))
    (set!
      (array-ref records 1)
      (FixtureObject
        (git.Tree)
        (buffer.byte-buf-builder-finish-string (& out))
        root))
    (set!
      (array-ref records 2)
      (FixtureObject (git.Tree) (one-tree "100644" "plain" (& plain)) dir))
    (set!
      (array-ref records 3)
      (FixtureObject (git.Blob) (plain-content) plain))
    (set! (array-ref records 4) (FixtureObject (git.Blob) "run\n" run))
    records))

(define (assert-round-trip [result : (& planned plan.Plan)] [hex : (& str)]) : unit
  (let
    [bytes : (& planned str) (plan.inventory-bytes result)]
    [expected : String (golden.git-inventory-test-from-hex hex)]
    (check (string.eq bytes (& expected)) "planner golden differs")
    (match (inventory.git-inventory-decode bytes)
      [(Err reason) (io.panic reason)]
      [(Ok decoded)
        (match (inventory.git-inventory-encode (& decoded))
          [(Err reason) (io.panic reason)]
          [(Ok encoded)
            (check (string.eq bytes (& encoded)) "planner inventory round trip")])])))

(define (component-borrow-address [view : (& str)]) : u64
  ;; Native str borrows carry the address of their descriptor.
  (unsafe
    (ptr-read (ptr-cast (ptr-addr-of view) : (Ptr u64)))))

(define (assert-component-borrows
  [row : (& owner plan.Entry)]
  [spelling : (& str)]) : unit
  (let
    [first : u64 (component-borrow-address (plan.entry-component row))]
    (for [_ (iterator.range 0 64)]
      (let
        [view : (& owner str) (plan.entry-component row)]
        (check (string.eq view spelling) "exact component spelling")
        (check
          (= (component-borrow-address view) first)
          "component accessor must borrow the same stored descriptor")))))

(define (assert-rows [result : (& planned plan.Plan)]) : unit
  (let
    [dir : (& planned plan.Entry) (plan.entry result 0)]
    [plain : (& planned plan.Entry) (plan.entry result 1)]
    [run : (& planned plan.Entry) (plan.entry result 2)]
    (check (= (plan.plan-usage result).entries 3) "plan entry count")
    (check (= (plan.plan-usage result).lookups 4) "plan lookup count")
    (check (= (plan.plan-usage result).blob-bytes 262) "plan blob total")
    (check (= (plan.entry-subtree-end dir) 2) "directory subtree end")
    (check (= (plan.entry-subtree-end plain) -1) "file subtree sentinel")
    (check (= (plan.entry-depth plain) 2) "file depth")
    (check (= (plan.entry-blob-length plain) 258) "verified file length")
    (check
      (= (inventory.git-inventory-kind-tag (plan.entry-kind dir)) 1)
      "directory kind")
    (check
      (= (inventory.git-inventory-kind-tag (plan.entry-kind run)) 3)
      "executable kind")
    (assert-component-borrows dir "dir")
    (assert-component-borrows plain "plain")
    (assert-component-borrows run "run")
    (let
      [used : (& planned plan.Usage) (plan.plan-usage result)]
      [width : i64
        (git.git-object-id-bytes (copy-format (plan.plan-root result)))]
      [identities : i64 (* 5 (plan.id-allocation width))]
      ;; The three paths occupy 8, 16 and 8 bytes after alignment.
      [paths : i64 32]
      [names : i64 (* 3 8)]
      [wire : i64
        (collision.git-collision-allocation-size used.inventory-bytes)]
      (check
        (=
          used.frozen-bytes
          (+ (* 3 plan.entry-bytes) identities paths names wire))
        "frozen budget charges aligned component storage"))
    (check (string.eq (plan.entry-path plain) "dir/plain") "inventory path")
    (check
      (match (plan.entry-parent dir)
        [(Root) true]
        [_ false])
      "root sentinel")
    (check
      (match (plan.entry-parent plain)
        [(Directory i) (= i 0)]
        [_ false])
      "parent index")))

(define (golden-case
  [format : git.GitObjectFormat]
  [profile : i64]
  [hex : (& str)]) : unit
  (let
    [records : (__tl_dyn-array FixtureObject) (fixture format profile)]
    [digest : (-> String String) (fixture-digest format profile)]
    [lookup : (-> String git.ResultGitObjectRecord)
      (fixture-lookup format profile)]
    [source : Source (fixture-source lookup digest)]
    [commit : git.GitVerifiedCommit
      (resolve (& (array-ref records 0).id) lookup digest)]
    (match (build-plan (& commit) (plan.v1-limits) (& source))
      [(Err _) (io.panic "golden plan rejected")]
      [(Ok result)
        (assert-round-trip (& result) hex)
        (if (= profile 1)
          (assert-rows (& result))
          (check
            (= (plan.plan-usage (& result)).entries 0)
            "empty root produced an entry"))])))

(define (assert-shared [result : (& planned plan.Plan)]) : unit
  (let
    [first : (& planned plan.Entry) (plan.entry result 0)]
    [second : (& planned plan.Entry) (plan.entry result 2)]
    [last-file : (& planned plan.Entry) (plan.entry result 3)]
    [first-id : (& planned git.GitObjectId) (plan.entry-id first)]
    [second-id : (& planned git.GitObjectId) (plan.entry-id second)]
    (check
      (= (plan.plan-usage result).entries 5)
      "shared tree must expand twice")
    (check
      (= (plan.plan-usage result).lookups 6)
      "logical lookups must include repetitions")
    (check
      (= (plan.plan-usage result).blob-bytes 520)
      "shared blobs charged per entry")
    (check
      (string.eq (& first-id.hex) (& second-id.hex))
      "shared directory IDs")
    (check (= (plan.entry-subtree-end second) 4) "second span")
    (check
      (string.eq (plan.entry-path last-file) "other/plain")
      "second expanded path")
    (check
      (match (plan.entry-parent last-file)
        [(Directory i) (= i 2)]
        [_ false])
      "second directory parent")))

(define (test-shared) : unit
  (let
    [format : git.GitObjectFormat (git.Sha256)]
    [profile : i64 2]
    [records : (__tl_dyn-array FixtureObject) (fixture format profile)]
    [digest : (-> String String) (fixture-digest format profile)]
    [lookup : (-> String git.ResultGitObjectRecord)
      (fixture-lookup format profile)]
    [source : Source (fixture-source lookup digest)]
    [commit : git.GitVerifiedCommit
      (resolve (& (array-ref records 0).id) lookup digest)]
    (match (build-plan (& commit) (plan.v1-limits) (& source))
      [(Err _) (io.panic "shared graph rejected")]
      [(Ok result)
        (assert-shared (& result))
        (test-exact (& commit) (& source) (& result))
        (test-mutation (& result) (& source) digest)])))

(define (test-exact
  [commit : (& git.GitVerifiedCommit)]
  [source : (& Source)]
  [original : (& planned plan.Plan)]) : unit
  (let
    [used : (& planned plan.Usage) (plan.plan-usage original)]
    [limits : plan.Limits (plan.v1-limits)]
    (set! limits.depth 2)
    (set! limits.entries used.entries)
    (set! limits.lookups used.lookups)
    (set! limits.tree-bytes used.tree-bytes)
    (set! limits.blob-bytes 258)
    (set! limits.total-blob-bytes used.blob-bytes)
    (set! limits.component.max-input-bytes 5)
    (set! limits.component.max-utf16-units 5)
    (set! limits.component.max-key-bytes 5)
    (set! limits.path-bytes 11)
    (set! limits.retained-name-bytes used.retained-name-bytes)
    (set! limits.key-bytes used.collision-key-bytes)
    (set! limits.frozen-bytes used.frozen-bytes)
    (set! limits.work used.work)
    (match (build-plan commit limits source)
      [(Err _) (io.panic "exact limits rejected")]
      [(Ok tight)
        (check
          (string.eq
            (plan.inventory-bytes original)
            (plan.inventory-bytes (& tight)))
          "limits changed inventory bytes")
        (assert-shared (& tight))])
    (for [i (iterator.range 0 14)]
      (let
        [low : plan.Limits (plan.copy-limits (& limits))]
        (match i
          [0 (-= low.depth 1)]
          [1 (-= low.entries 1)]
          [2 (-= low.lookups 1)]
          [3 (-= low.tree-bytes 1)]
          [4 (-= low.blob-bytes 1)]
          [5 (-= low.total-blob-bytes 1)]
          [6 (-= low.component.max-input-bytes 1)]
          [7 (-= low.component.max-utf16-units 1)]
          [8 (-= low.component.max-key-bytes 1)]
          [9 (-= low.path-bytes 1)]
          [10 (-= low.retained-name-bytes 1)]
          [11 (-= low.key-bytes 1)]
          [12 (-= low.frozen-bytes 1)]
          [_ (-= low.work 1)])
        (match (build-plan commit low source)
          [(Err failure)
            (when
              (= i 12)
              (check
                (match (& failure.class)
                  [(FrozenLimit) true]
                  [_ false])
                "one byte below frozen usage rejects with FrozenLimit"))]
          [(Ok _) (io.panic "one-past limit accepted")])))))

(define (test-mutation
  [result : (& planned plan.Plan)]
  [source : (& Source)]
  [digest : (-> String String)]) : unit
  (let
    [row : (& planned plan.Entry) (plan.entry result 4)]
    [id (plan.entry-id row)]
    [fresh
      (source.lookup (string.copy (& id.hex)) (plan.entry-blob-length row))]
    [changed : plan.SourceResult
      (Object
        (git.GitObjectRecord (fixture-id (git.Sha256) 128) (git.Blob) "bad!")
        4)]
    (match (plan.verify-planned-blob row fresh digest)
      [(Ok bytes)
        (check
          (string.eq (& bytes) "run\n")
          "fresh read returned different bytes")]
      [(Err _) (io.panic "fresh read rejected")])
    (match (plan.verify-planned-blob row changed digest)
      [(Err (ObjectIdentity)) unit]
      [_ (io.panic "changed blob returned usable data")])))

(define (test-invalid-profile [profile : i64]) : unit
  (let
    [format : git.GitObjectFormat (git.Sha1)]
    [records : (__tl_dyn-array FixtureObject) (fixture format profile)]
    [digest : (-> String String) (fixture-digest format profile)]
    [lookup : (-> String git.ResultGitObjectRecord)
      (fixture-lookup format profile)]
    [source : Source (fixture-source lookup digest)]
    [commit : git.GitVerifiedCommit
      (resolve (& (array-ref records 0).id) lookup digest)]
    (match (build-plan (& commit) (plan.v1-limits) (& source))
      [(Ok _) (io.panic "invalid tree yielded a plan")]
      [(Err failure)
        (check
          (match (& failure.class)
            [(ActiveAncestor)
              (and (= profile 3) (= failure.depth 1) (= failure.entry-index 0))]
            [(Collision issue)
              (match (& issue.class)
                [(KeyAlias) (= profile 4)]
                [(KindConflict) (= profile 18)]
                [_ false])]
            [(UnsupportedMode) (and (>= profile 5) (<= profile 7))]
            [(MalformedTree) (or (= profile 17) (= profile 19))]
            [(Component _ offset)
              (and
                (>= profile 8)
                (<= profile 16)
                (>= offset 0)
                (= (array-ref failure.component.escaped 0) (cast 92 : u8)))]
            [_ false])
          "wrong failure class")])))

(define (test-all) : i64
  (golden-case (git.Sha1) 0 (& golden.git-inventory-sha1-empty))
  (golden-case (git.Sha1) 1 (& golden.git-inventory-sha1-mixed))
  (golden-case (git.Sha256) 0 (& golden.git-inventory-sha256-empty))
  (golden-case (git.Sha256) 1 (& golden.git-inventory-sha256-mixed))
  (test-shared)
  (for [profile (iterator.range 3 20)]
    (test-invalid-profile profile))
  (test-key-framing 20)
  (test-key-framing 21)
  (for [profile (iterator.range 0 7)]
    (test-callback profile))
  (test-before-lookup)
  (test-missing-root-storage)
  (test-chain 128)
  (test-chain 129)
  (for [seed (iterator.range 0 20)]
    (test-order seed))
  42)

(define (test-callback [profile : i64]) : unit
  (let
    [format : git.GitObjectFormat (git.Sha1)]
    [digest : (-> String String) (fixture-digest format 1)]
    [lookup : (-> String git.ResultGitObjectRecord) (fixture-lookup format 1)]
    [id : git.GitObjectId (fixture-id format 0)]
    [commit : git.GitVerifiedCommit (resolve (& id) lookup digest)]
    [bad : Source
      (Source
        (lambda ([_hex : String] [_limit : i64]) : plan.SourceResult
          (let
            [id : git.GitObjectId (fixture-id (git.Sha1) 32)]
            (match profile
              [0 (Missing)]
              [1 (Object (git.GitObjectRecord id (git.Tree) "") -1)]
              [2 (Object (git.GitObjectRecord id (git.Tree) "a") 0)]
              [3 (Object (git.GitObjectRecord id (git.Blob) "") 0)]
              [4
                (Object
                  (git.GitObjectRecord
                    (fixture-id (git.Sha256) 32)
                    (git.Tree)
                    "")
                  0)]
              [5
                (Object
                  (git.GitObjectRecord (fixture-id (git.Sha1) 33) (git.Tree) "")
                  0)]
              [_ (Object (git.GitObjectRecord id (git.Tree) "a") 1)])))
        digest)]
    (match (build-plan (& commit) (plan.v1-limits) (& bad))
      [(Ok _) (io.panic "invalid callback produced a plan")]
      [(Err failure)
        (check
          (= failure.entry-index -1)
          "callback failure should identify the root")
        (check
          (match (& failure.class)
            [(MissingObject) (= profile 0)]
            [(ObjectLength) (or (= profile 1) (= profile 2))]
            [(ObjectKind) (= profile 3)]
            [(ObjectIdentity) (>= profile 4)]
            [_ false])
          "wrong callback failure")])))

(define (test-before-lookup) : unit
  (let
    [format : git.GitObjectFormat (git.Sha1)]
    [digest : (-> String String) (fixture-digest format 0)]
    [lookup : (-> String git.ResultGitObjectRecord) (fixture-lookup format 0)]
    [id : git.GitObjectId (fixture-id format 0)]
    [commit : git.GitVerifiedCommit (resolve (& id) lookup digest)]
    [limits : plan.Limits (plan.v1-limits)]
    [source : Source
      (Source
        (lambda ([_hex : String] [_limit : i64]) : plan.SourceResult
          (io.panic "planner invoked lookup across a checked limit"))
        digest)]
    (set! limits.lookups 0)
    (match (build-plan (& commit) limits (& source))
      [(Err failure)
        (check
          (match (& failure.class)
            [(LookupLimit) true]
            [_ false])
          "wrong error for lookup limit")]
      [_ (io.panic "lookup limit must precede callback")])
    (let
      [raised : plan.Limits (plan.v1-limits)]
      (set! raised.entries 9223372036854775807)
      (match (build-plan (& commit) raised (& source))
        [(Err failure)
          (check
            (match (& failure.class)
              [(InvalidLimits) true]
              [_ false])
            "wrong error for overflowing caller limits")]
        [_ (io.panic "overflowing caller limits accepted")]))))

(define (test-missing-root-storage) : unit
  (let
    [format : git.GitObjectFormat (git.Sha1)]
    [digest : (-> String String) (fixture-digest format 0)]
    [lookup : (-> String git.ResultGitObjectRecord) (fixture-lookup format 0)]
    [id : git.GitObjectId (fixture-id format 0)]
    [commit : git.GitVerifiedCommit (resolve (& id) lookup digest)]
    [source : Source
      (Source
        (lambda ([_hex : String] [_limit : i64]) : plan.SourceResult
          (Missing))
        digest)]
    [before : arena.ArenaMark (arena.mark)]
    (for [_ (iterator.range 0 128)]
      (match (build-plan (& commit) (plan.v1-limits) (& source))
        [(Err failure)
          (check
            (match (& failure.class)
              [(MissingObject) true]
              [_ false])
            "missing root returned wrong error")]
        [(Ok _) (io.panic "missing root accepted")]))
    (check
      (arena.mark-eq? before (arena.mark))
      "missing root retained caller storage")))

(define (test-chain [depth : i64]) : unit
  (let
    [format : git.GitObjectFormat (git.Sha1)]
    [digest : (-> String String) (fixture-digest format depth)]
    [lookup : (-> String git.ResultGitObjectRecord)
      (fixture-lookup format depth)]
    [source : Source (fixture-source lookup digest)]
    [id : git.GitObjectId (fixture-id format 0)]
    [commit : git.GitVerifiedCommit (resolve (& id) lookup digest)]
    (match (build-plan (& commit) (plan.v1-limits) (& source))
      [(Err failure)
        (check
          (and
            (= depth 129)
            (= failure.depth 129)
            (match (& failure.class)
              [(DepthLimit) true]
              [_ false]))
          "depth failure has wrong context")]
      [(Ok walk)
        (check (= depth 128) "one-past v1 depth accepted")
        (check (= (plan.plan-usage (& walk)).lookups 129) "chain lookup count")
        (for [i (iterator.range 0 depth)]
          (check
            (= (plan.entry-depth (plan.entry (& walk) i)) (+ i 1))
            "chain depth")
          (check
            (= (plan.entry-subtree-end (plan.entry (& walk) i)) depth)
            "chain span"))])))

(define (test-order [seed : i64]) : unit
  (let
    [format : git.GitObjectFormat (git.Sha256)]
    [profile : i64 2]
    [digest : (-> String String) (fixture-digest format profile)]
    [lookup : (-> String git.ResultGitObjectRecord)
      (fixture-lookup format profile)]
    [permuted : (-> String git.ResultGitObjectRecord)
      (lambda ([hex : String]) : git.ResultGitObjectRecord
        (let
          [records : (__tl_dyn-array FixtureObject) (fixture (git.Sha256) 2)]
          (for [i (iterator.range 0 5)]
            (let
              [j : i64 (% (+ seed (* i (+ 1 (% seed 4)))) 5)]
              [record : (& records FixtureObject) (& (array-ref records j))]
              (when
                (string.eq (& hex) (& record.id.hex))
                (return (Ok (record-copy record))))))
          (Missing)))]
    [id : git.GitObjectId (fixture-id format 0)]
    [commit : git.GitVerifiedCommit (resolve (& id) permuted digest)]
    [first : Source (fixture-source lookup digest)]
    [second : Source (fixture-source permuted digest)]
    (match (build-plan (& commit) (plan.v1-limits) (& first))
      [(Err _) (io.panic "source order baseline failed")]
      [(Ok baseline)
        (match (build-plan (& commit) (plan.v1-limits) (& second))
          [(Err _) (io.panic "source order permutation failed")]
          [(Ok result)
            (assert-shared (& result))
            (check
              (=
                (plan.plan-usage (& baseline)).work
                (plan.plan-usage (& result)).work)
              "source order changed work")
            (check
              (string.eq
                (plan.inventory-bytes (& baseline))
                (plan.inventory-bytes (& result)))
              "source order changed inventory")])])))

(define (test-key-framing [profile : i64]) : unit
  (let
    [format : git.GitObjectFormat (git.Sha1)]
    [digest : (-> String String) (fixture-digest format profile)]
    [lookup : (-> String git.ResultGitObjectRecord)
      (fixture-lookup format profile)]
    [source : Source (fixture-source lookup digest)]
    [id : git.GitObjectId (fixture-id format 0)]
    [commit : git.GitVerifiedCommit (resolve (& id) lookup digest)]
    [limits : plan.Limits (plan.v1-limits)]
    (set!
      limits.component.max-key-bytes
      (if (= profile 20)
        3
        33))
    (match (build-plan (& commit) limits (& source))
      [(Err _) (io.panic "admitted key fixture failed")]
      [(Ok walk)
        (if (= profile 20)
          (let
            [used (plan.plan-usage (& walk))]
            (check
              (= used.entries 2)
              "punctuation and empty keys took two rows")
            (check
              (= used.collision-key-bytes 3)
              "punctuation and empty key size")
            (check
              (string.eq
                (plan.entry-component (plan.entry (& walk) 1))
                "／＼：")
              "key replaced the filename"))
          (check
            (= (plan.plan-usage (& walk)).collision-key-bytes 33)
            "Unicode key expansion was not charged"))])
    (let
      [one-past : plan.Limits (plan.v1-limits)]
      (set!
        one-past.component.max-key-bytes
        (if (= profile 20)
          2
          32))
      (match (build-plan (& commit) one-past (& source))
        [(Err failure)
          (check
            (match (& failure.class)
              [(Component _ _) true]
              [_ false])
            "key expansion should fail admission")]
        [(Ok _) (io.panic "one-past Unicode key size accepted")]))))