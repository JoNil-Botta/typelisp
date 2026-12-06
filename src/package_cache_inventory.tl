;; Offline verification for host-Git package checkouts. The raw commit binds
;; the inventory root to the lock, reconstructed Git trees bind the record IDs
;; to that root, and file contents are checked against their Git blob IDs.
(import git_checkout_inventory_core as inv)
(import git_object_core as git)
(import stdlib.byte_buf as bytes)
(import stdlib.byte_buf_core as buffer)
(import stdlib.crypto_sha1_git as sha1)
(import stdlib.crypto_sha256 as sha256)
(cfg windows (import stdlib.env))
(import stdlib.fs)
(import stdlib.hashmap)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.string)
(import stdlib.vector)
(import (hashmap.hashmap String i64) as name_map)
(import (vector.vector String) as names)

(define package-cache-inventory-name : String
  ".typelisp-cache-inventory")
(define package-cache-commit-proof-name : String
  ".typelisp-cache-commit")
(define package-cache-metadata-name : String
  "typelisp-cache-entry.txt")
(define package-cache-complete-marker-name : String
  ".typelisp-cache-complete")

(define (package-cache-inventory-bookkeeping? [name : (& str)])
  (:cold) : bool
  (or
    (string.eq name ".git")
    (string.eq name (& package-cache-inventory-name))
    (string.eq name (& package-cache-commit-proof-name))
    (string.eq name (& package-cache-metadata-name))
    (string.eq name (& package-cache-complete-marker-name))))

;; The root target directory permits generated files alongside tracked entries.
(define (package-inventory-build-output? [normalized : (& str)])
  (:cold) : bool
  (let
    [size : i64 (string.string-length normalized)]
    (unless
      (or (= size 6) (and (> size 6) (= (git.git-object-byte normalized 6) 47)))
      (return false))
    (for [i (iterator.range 0 6)]
      (let
        [byte : i64 (git.git-object-byte normalized i)]
        (unless
          (=
            (cfg windows (cast (env.ascii-fold (cast byte : u8)) : i64) byte)
            (git.git-object-byte "target" i))
          (return false))))
    true))

(define (package-inventory-native-search-path? [normalized : (& str)])
  (:cold) : bool
  (let
    [separator : i64 (string.index-of-byte normalized 0 (cast 47 : u8))]
    [first : String
      (if (< separator 0)
        (string.copy normalized)
        (string.substring normalized 0 separator))]
    (and
      (not (package-inventory-build-output? normalized))
      (not (package-cache-inventory-bookkeeping? (& first))))))

;; Count the terminating NUL and reserve the two-character wildcard suffix
;; used by the Windows directory reader.
(define (package-inventory-windows-path-fits? [units : i64] [directory : bool])
  (:cold) : bool
  (and
    (> units 0)
    (<=
      units
      (if directory
        258
        260))))

(cfg
  windows
  (define (package-inventory-windows-destination-error
    [entry : (& str)]
    [inventory : (& owner inv.GitCheckoutInventory)])
    (:cold) : String
    (unless
      (package-inventory-windows-path-fits?
        (fs.windows-full-path-units entry)
        true)
      (return (string.copy entry)))
    (let
      [names : (Array String 4)
        (array
          (string.copy (& package-cache-inventory-name))
          (string.copy (& package-cache-commit-proof-name))
          (string.copy (& package-cache-metadata-name))
          (string.copy (& package-cache-complete-marker-name)))]
      (for [name (& names)]
        (let
          [path : String (fs.path-join entry name)]
          (unless
            (package-inventory-windows-path-fits?
              (fs.windows-full-path-units (& path))
              false)
            (return path)))))
    (for [index (iterator.range 0 (array-length inventory.entries))]
      (let
        [record : (& owner inv.GitInventoryEntry)
          (& (array-ref inventory.entries index))]
        [path : String (fs.path-join entry (& record.path))]
        (unless
          (package-inventory-windows-path-fits?
            (fs.windows-full-path-units (& path))
            (= (inv.git-inventory-kind-tag (& record.kind)) 1))
          (return path))))
    ""))

(define (package-inventory-commit-format [commit : (& str)])
  (:cold) : git.GitObjectFormat
  (if (= (string.string-length commit) 40)
    (Sha1)
    (Sha256)))

(define (package-inventory-sha1 [preimage : String])
  (:cold) : String
  (match (sha1.git-digest (bytes.str-as-bytes (& preimage)))
    [(GitSha1FinalizeErr _) ""]
    [(GitSha1FinalizeOk digest)
      (let
        [out : buffer.ByteBufBuilder (buffer.byte-buf-builder-with-capacity 20)]
        (for [i (iterator.range 0 20)]
          (buffer.byte-buf-builder-push
            (&mut out)
            (sha1.digest-byte (& digest) i)))
        (buffer.byte-buf-builder-finish-string (& out)))]))

(define (package-inventory-sha256 [preimage : String])
  (:cold) : String
  (match (sha256.digest (bytes.str-as-bytes (& preimage)))
    [(Sha256FinalizeErr _) ""]
    [(Sha256FinalizeOk digest)
      (let
        [out : buffer.ByteBufBuilder (buffer.byte-buf-builder-with-capacity 32)]
        (for [i (iterator.range 0 32)]
          (buffer.byte-buf-builder-push
            (&mut out)
            (sha256.digest-byte (& digest) i)))
        (buffer.byte-buf-builder-finish-string (& out)))]))

(define (package-inventory-digest [preimage : (& str)])
  (:cold) : String
  (match (sha256.digest (bytes.str-as-bytes preimage))
    [(Sha256FinalizeOk digest) (sha256.to-hex (& digest))]
    [_ ""]))

(define (package-inventory-object-id
  [format : (& git.GitObjectFormat)]
  [kind : git.GitObjectKind]
  [content : (& str)])
  (:cold) : git.ResultGitObjectId
  (match format
    [(Sha1)
      (git.git-object-identity (Sha1) kind content package-inventory-sha1)]
    [(Sha256)
      (git.git-object-identity (Sha256) kind content package-inventory-sha256)]))

(define (package-inventory-verified-commit [commit : (& str)] [raw : (& str)])
  (:cold) : git.ResultGitCommit
  (let
    [format : git.GitObjectFormat (package-inventory-commit-format commit)]
    [observed (try (package-inventory-object-id (& format) (Commit) raw))]
    (unless
      (string.eq (& observed.hex) commit)
      (return (Err "checkout inventory commit proof does not match the lock")))
    (git.git-object-decode-commit
      format
      raw
      (& (git.GitObjectLimits 16777216 1024 0 0 0 0 0)))))

(define (package-inventory-mode [kind : (& inv.GitInventoryKind)])
  (:cold) : String
  (match kind
    [(Directory) "40000 "]
    [(Regular) "100644 "]
    [(Executable) "100755 "]))

(defstruct PackageBlobHash
  (sha1 sha1.GitSha1State)
  (sha256 sha256.Sha256State)
  (use-sha1 bool))

(define (package-blob-update!
  [state : (&mut PackageBlobHash)]
  [data : (& bytes)])
  (:cold) : bool
  (if state.use-sha1
    (match (sha1.update! (&mut state.sha1) data)
      [(GitSha1UpdateOk) true]
      [_ false])
    (match (sha256.update! (&mut state.sha256) data)
      [(Sha256UpdateOk) true]
      [_ false])))

(define (package-blob-finished?
  [state : (&mut PackageBlobHash)]
  [expected : (& str)])
  (:cold) : bool
  (if state.use-sha1
    (match (sha1.finalize! (&mut state.sha1))
      [(GitSha1FinalizeErr _) false]
      [(GitSha1FinalizeOk digest)
        (for [i (iterator.range 0 20)]
          (when
            (!=
              (cast (sha1.digest-byte (& digest) i) : i64)
              (git.git-object-byte expected i))
            (return false)))
        true])
    (match (sha256.finalize! (&mut state.sha256))
      [(Sha256FinalizeErr _) false]
      [(Sha256FinalizeOk digest)
        (for [i (iterator.range 0 32)]
          (when
            (!=
              (cast (sha256.digest-byte (& digest) i) : i64)
              (git.git-object-byte expected i))
            (return false)))
        true])))

(define (package-blob-read!
  [file : (& io.FileHandle)]
  [state : (&mut PackageBlobHash)]
  [remaining : i64])
  (:cold) : i64
  (with-arena
    chunk-scratch
    (match (io.file-read-chunk
      file
      (if (> remaining 65536)
        65536
        (+ remaining 1)))
      [(ErrIoRead _) -2]
      [(OkIoRead chunk)
        (let
          [length : i64 (bytes.length (& chunk.bytes))]
          (cond
            [chunk.eof 0]
            [(or (= length 0) (> length remaining)) -1]
            [(package-blob-update! state (bytes.as-bytes (& chunk.bytes)))
              length]
            [else -1]))])))

(defenum BlobVerification
  (BlobMatches)
  (BlobMismatch)
  (BlobUnavailable))

(define (package-blob-hash-matches?
  [file : (& io.FileHandle)]
  [use-sha1 : bool]
  [entry : (& inv.GitInventoryEntry)])
  (:cold) : BlobVerification
  (let
    [state : PackageBlobHash (PackageBlobHash (sha1.new) (sha256.new) use-sha1)]
    [size : String (string.int->string entry.blob-length)]
    [prefix : String (str_cat.str-cat-scoped "blob " size)]
    [end : bytes.ByteBuf (bytes.push (bytes.with-capacity 1) (cast 0 : u8))]
    [remaining : i64 entry.blob-length]
    (unless
      (and
        (package-blob-update! (&mut state) (bytes.str-as-bytes (& prefix)))
        (package-blob-update! (&mut state) (bytes.as-bytes (& end))))
      (return BlobUnavailable))
    (while true
      (let
        [read : i64 (package-blob-read! file (&mut state) remaining)]
        (when
          (<= read 0)
          (return
            (cond
              [(= read -2) BlobUnavailable]
              [(and
                  (= read 0)
                  (= remaining 0)
                  (package-blob-finished? (&mut state) (& entry.object-id)))
                BlobMatches]
              [else BlobMismatch])))
        (-= remaining read)))
    BlobUnavailable))

(define (package-inventory-check-blob
  [format : (& git.GitObjectFormat)]
  [path : (& str)]
  [entry : (& inv.GitInventoryEntry)])
  (:cold) : BlobVerification
  (let
    [executable : bool (= (inv.git-inventory-kind-tag (& entry.kind)) 3)]
    (match (fs.try-regular-file-matches? path entry.blob-length executable)
      [(ErrIoBool _) BlobUnavailable]
      [(OkIoBool matches)
        (if (not matches)
          BlobMismatch
          (match (io.file-open path (OpenRead))
            [(ErrIoFile _) BlobUnavailable]
            [(OkIoFile file)
              (let
                [result : BlobVerification
                  (package-blob-hash-matches?
                    (& file)
                    (= (inv.git-inventory-format-tag format) 1)
                    entry)]
                (match (io.file-close file)
                  [(OkIoUnit) result]
                  [(ErrIoUnit _) BlobUnavailable]))]))])))

(defstruct VerificationError
  (reason String)
  (path String)
  (unavailable bool))

(defenum ResultPackageInventoryWalk
  (Ok i64)
  (Err VerificationError))

(define (invalid [reason : String]) : VerificationError
  (VerificationError reason "" false))

(define (unavailable [reason : String]) : VerificationError
  (VerificationError reason "" true))

(define (package-inventory-check-directory [path : (& str)] [display : (& str)]) : ResultPackageInventoryWalk
  (match (fs.try-file-kind-no-follow path)
    [(OkFsFileKind kind)
      (if (fs.file-kind-directory? kind)
        (Ok 0)
        (Err
          (package-inventory-mismatch
            "invalid checkout directory"
            display
            false)))]
    [(ErrFsFileKind (IoNotFound _))
      (Err
        (package-inventory-mismatch "invalid checkout directory" display false))]
    [(ErrFsFileKind _)
      (Err
        (package-inventory-mismatch
          "cannot inspect checkout directory"
          display
          true))]))

(define (package-inventory-directory-kind [path : (& str)] [root : bool])
  (:cold) : String
  (if root
    "."
    (string.copy path)))

(define (package-inventory-mismatch
  [action : (& str)]
  [path : (& str)]
  [unavailable? : bool])
  (:cold) : VerificationError
  (VerificationError
    (str_cat.str-cat-scoped "checkout inventory: " action)
    (string.copy path)
    unavailable?))

(define (verification-message
  [failure : (& VerificationError)]
  [path : (& str)]) : String
  (if (string.eq path "")
    (string.copy (& failure.reason))
    (string.concat4-borrowed (& failure.reason) " at `" path "`")))

;; The decoder has already checked parent relationships and canonical order.
;; Each frame enumerates actual names byte-for-byte, then consumes exactly its
;; immediate children plus their subtrees. Only verified direct children enter
;; the reconstructed Git tree preimage.
(define (package-inventory-verify-tree
  [inventory : (& owner inv.GitCheckoutInventory)]
  [dir : (& str)]
  [relative : (& str)]
  [tree : (& str)]
  [index : i64]
  [depth : i64]
  [derived : bool])
  (:cold) : ResultPackageInventoryWalk
  (let
    [root : bool (= depth 0)]
    [display : String (package-inventory-directory-kind relative root)]
    (when
      (> depth fs.owned-tree-max-depth)
      (return
        (Err
          (package-inventory-mismatch
            "invalid checkout directory"
            (& display)
            false))))
    (let
      [_ (try (package-inventory-check-directory dir (& display)))]
      [listing : fs.FsStringVector
        (match (fs.try-read-dir dir)
          [(OkIoStringVector items) items]
          [_
            (return
              (Err (package-inventory-mismatch "cannot list" (& display) true)))])]
      [actual : name_map.Map
        (name_map.with-capacity (names.len (& listing.items)))]
      [actual-count : i64 0]
      [expected-count : i64 0]
      [tracked-target : bool false]
      [cursor : i64 index]
      [parent-length : i64
        (if root
          -1
          (string.string-length relative))]
      [raw : buffer.ByteBufBuilder (buffer.byte-buf-builder-new)]
      (for [i (iterator.range 0 (names.len (& listing.items)))]
        (let
          [name : String (names.get (& listing.items) i "")]
          (unless
            (and root (package-cache-inventory-bookkeeping? (& name)))
            (name_map.insert-ref! (&mut actual) name 1)
            (+= actual-count 1))))
      (while (< cursor (array-length inventory.entries))
        (let
          [entry : (& owner inv.GitInventoryEntry)
            (& (array-ref inventory.entries cursor))]
          (when
            (or
              (!=
                (inv.git-inventory-path-parent-length (& entry.path))
                parent-length)
              (and
                (not root)
                (not (string.is-string-prefix-at (& entry.path) relative 0))))
            (break))
          (let
            [name : (& owner str)
              (string.substring-view
                (& entry.path)
                (+ parent-length 1)
                (- (string.string-length (& entry.path)) (+ parent-length 1)))]
            [directory : bool (= (inv.git-inventory-kind-tag (& entry.kind)) 1)]
            [target : bool (and root (package-inventory-build-output? name))]
            (unless
              (and
                (name_map.contains-borrowed? (& actual) name)
                (< (string.index-of-byte name 0 (cast 92 : u8)) 0)
                (< (string.index-of-byte name 0 (cast 58 : u8)) 0))
              (return
                (Err
                  (package-inventory-mismatch
                    "missing or unsupported path"
                    (& entry.path)
                    false))))
            (when target (set! tracked-target true))
            (+= cursor 1)
            (+= expected-count 1)
            (let
              [path : String (fs.path-join dir name)]
              (if directory
                (let
                  [next
                    (try
                      (package-inventory-verify-tree
                        inventory
                        (& path)
                        (& entry.path)
                        (& entry.object-id)
                        cursor
                        (+ depth 1)
                        (or derived target)))]
                  (set! cursor next))
                (match (package-inventory-check-blob
                  (& inventory.format)
                  (& path)
                  entry)
                  [(BlobMatches) unit]
                  [(BlobMismatch)
                    (return
                      (Err
                        (package-inventory-mismatch
                          "changed file"
                          (& entry.path)
                          false)))]
                  [(BlobUnavailable)
                    (return
                      (Err
                        (package-inventory-mismatch
                          "cannot read file"
                          (& entry.path)
                          true)))])))
            (buffer.byte-buf-builder-append-string
              (&mut raw)
              (package-inventory-mode (& entry.kind)))
            (buffer.byte-buf-builder-append-string
              (&mut raw)
              (string.copy name))
            (buffer.byte-buf-builder-push (&mut raw) (cast 0 : u8))
            (buffer.byte-buf-builder-append-string
              (&mut raw)
              (string.copy (& entry.object-id))))))
      (when
        (and
          root
          (not tracked-target)
          (name_map.contains-borrowed? (& actual) "target"))
        (match (fs.try-file-kind-no-follow (& (fs.path-join dir "target")))
          [(OkFsFileKind kind)
            (when (fs.file-kind-directory? kind) (-= actual-count 1))]
          [(ErrFsFileKind _)
            (return
              (Err
                (package-inventory-mismatch
                  "cannot inspect checkout directory"
                  "target"
                  true)))]))
      (unless
        (or derived (= actual-count expected-count))
        (return
          (Err
            (package-inventory-mismatch
              "unexpected checkout entries"
              (& display)
              false))))
      (let
        [body : String (buffer.byte-buf-builder-finish-string (& raw))]
        (match (package-inventory-object-id
          (& inventory.format)
          (Tree)
          (& body))
          [(Ok id)
            (if (string.eq (& id.binary) tree)
              (Ok cursor)
              (Err
                (package-inventory-mismatch
                  "Git tree ID mismatch"
                  (& display)
                  false)))]
          [(Err message) (Err (invalid message))])))))

(define (package-inventory-verify
  [root : (& str)]
  [commit : (& str)]
  [raw : (& str)]
  [inventory : (& inv.GitCheckoutInventory)])
  (:cold) : ResultPackageInventoryWalk
  (let
    [decoded
      (match (package-inventory-verified-commit commit raw)
        [(Ok value) value]
        [(Err message) (return (Err (invalid message)))])]
    [id
      (match (git.git-object-id-from-hex
        (package-inventory-commit-format commit)
        commit)
        [(Ok value) value]
        [(Err message) (return (Err (invalid message)))])]
    (unless
      (and
        (=
          (inv.git-inventory-format-tag (& inventory.format))
          (inv.git-inventory-format-tag (& id.format)))
        (string.eq (& inventory.commit) (& id.binary))
        (string.eq (& inventory.tree) (& decoded.tree.binary)))
      (return
        (Err
          (invalid
            "checkout inventory does not match the locked commit and tree"))))
    (let
      [count
        (try
          (package-inventory-verify-tree
            inventory
            root
            ""
            (& inventory.tree)
            0
            0
            false))]
      (if (= count (array-length inventory.entries))
        (Ok count)
        (Err (invalid "checkout inventory: unconsumed records"))))))

(define (package-inventory-size-from-listing [text : (& text str)])
  (:cold) : i64
  (let
    [digits : (& text str) (string.trim-left-view text)]
    [size : i64 (string.string-length digits)]
    [value : i64 0]
    (when (= size 0) (return -1))
    (for [i (iterator.range 0 size)]
      (let
        [digit : i64 (- (git.git-object-byte digits i) 48)]
        (when
          (or
            (< digit 0)
            (> digit 9)
            (> value (/ (- inv.git-inventory-max-i64 digit) 10)))
          (return -1))
        (set! value (+ (* 10 value) digit))))
    value))

(defenum ResultPackageInventoryEntry
  (Ok inv.GitInventoryEntry)
  (Err String))

;; git ls-tree -r -t -l -z --full-tree: MODE TYPE OID SIZE<TAB>PATH<NUL>.
(define (package-inventory-listing-entry
  [format : (& git.GitObjectFormat)]
  [row : (& row str)])
  (:cold) : ResultPackageInventoryEntry
  (let
    [tab : i64 (string.index-of-byte row 0 (cast 9 : u8))]
    [width : i64
      (if (= (inv.git-inventory-format-tag format) 1)
        40
        64)]
    [id-end : i64 (+ 12 width)]
    (when
      (or (<= tab id-end) (!= (git.git-object-byte row id-end) 32))
      (return (Err "checkout inventory: invalid Git tree listing")))
    (let
      [prefix : (& row str) (string.substring-view row 0 12)]
      [directory : bool (string.eq prefix "040000 tree ")]
      [kind : inv.GitInventoryKind
        (cond
          [directory (Directory)]
          [(string.eq prefix "100644 blob ") (Regular)]
          [(string.eq prefix "100755 blob ") (Executable)]
          [else
            (return (Err "checkout inventory: unsupported Git tree entry mode"))])]
      [size : i64
        (if directory
          0
          (package-inventory-size-from-listing
            (string.substring-view row (+ id-end 1) (- tab (+ id-end 1)))))]
      [oid : (& row str) (string.substring-view row 12 width)]
      [id
        (match (git.git-object-id-from-hex
          (if (= width 40)
            (Sha1)
            (Sha256))
          oid)
          [(Ok value) value]
          [(Err message) (return (Err message))])]
      (when
        (< size 0)
        (return (Err "checkout inventory: invalid Git blob size")))
      (Ok
        (inv.GitInventoryEntry
          kind
          (string.substring
            row
            (+ tab 1)
            (- (string.string-length row) (+ tab 1)))
          id.binary
          size)))))

(define (package-inventory-from-git
  [commit : (& str)]
  [raw : (& str)]
  [listing : (& listing str)])
  (:cold) : inv.ResultGitCheckoutInventory
  (let
    [format : git.GitObjectFormat (package-inventory-commit-format commit)]
    [id
      (match (git.git-object-id-from-hex
        (package-inventory-commit-format commit)
        commit)
        [(Ok value) value]
        [(Err message) (return (Err message))])]
    [decoded
      (match (package-inventory-verified-commit commit raw)
        [(Ok value) value]
        [(Err message) (return (Err message))])]
    [length : i64 (string.string-length listing)]
    [count : i64 0]
    [cursor : i64 0]
    (for [i (iterator.range 0 length)]
      (when (= (git.git-object-byte listing i) 0) (+= count 1)))
    (let
      [entries : (__tl_dyn-array inv.GitInventoryEntry)
        (__tl_make-array inv.GitInventoryEntry count)]
      (for [i (iterator.range 0 count)]
        (let
          [end : i64 (string.index-of-byte listing cursor (cast 0 : u8))]
          [row : (& listing str)
            (string.substring-view listing cursor (- end cursor))]
          [entry
            (match (package-inventory-listing-entry (& format) row)
              [(Ok value) value]
              [(Err message) (return (Err message))])]
          (set! (array-ref entries i) entry)
          (set! cursor (+ end 1))))
      (if (= cursor length)
        (Ok
          (inv.GitCheckoutInventory
            format
            id.binary
            decoded.tree.binary
            entries))
        (Err "checkout inventory: unterminated Git tree listing")))))

(test
  package-inventory-destination-path-budget
  (unless
    (and
      (package-inventory-windows-path-fits? 258 true)
      (not (package-inventory-windows-path-fits? 259 true))
      (package-inventory-windows-path-fits? 260 false)
      (not (package-inventory-windows-path-fits? 261 false))
      (not (package-inventory-windows-path-fits? 0 false)))
    (io.panic
      "Windows checkout path budget must include the terminator and directory wildcard")))

(test
  package-inventory-native-search-root-policy
  (unless
    (and
      (package-inventory-native-search-path? "vendor/lib")
      (package-inventory-native-search-path? "vendor/target")
      (not (package-inventory-native-search-path? "target"))
      (not (package-inventory-native-search-path? "target/dev"))
      (not (package-inventory-native-search-path? ".git/objects")))
    (io.panic
      "native search roots must be outside checkout inventory exclusions")))