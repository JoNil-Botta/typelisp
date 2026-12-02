;; package_cache_core.tl - Deterministic package cache layout helpers.
;;
;; This module plans local cache entries for normalized remote package
;; dependencies and classifies existing entries as reusable, missing, or
;; partial/corrupt, or unreadable. It does not fetch, resolve tag/branch pins, or update
;; lockfiles itself; build_cli_core.tl consumes these helpers for package build
;; cache reuse/refetch and lockfile integration.
(import package_cache_inventory as inventory)
(import git_checkout_inventory_core as codec)
(import stdlib.iterator)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.fs)
(import stdlib.byte_buf)
(import stdlib.io)
(import stdlib.crypto_sha256 as sha256)
(import stdlib.string)
(import stdlib.hashmap)
(import stdlib.vector)
(import git_object_core as git)
(import (hashmap.hashmap String String) as blob_map)

;; Command-owned copies of authenticated blob identities. Workers receive the
;; root and inventory digest and rebuild the same index from its proof file.
(defstruct PackageSourceIndex
  (root String)
  (digest String)
  (blobs blob_map.Map))

(import (vector.vector PackageSourceIndex core) as source_indexes)

(defstruct PackageSourceInputs
  (indexes source_indexes.Vec))

(define (package-source-inputs-empty) : PackageSourceInputs
  (PackageSourceInputs (source_indexes.new)))

(define (clone-package-source-inputs [inputs : (& inputs PackageSourceInputs)]) : PackageSourceInputs
  (let
    [out : PackageSourceInputs (package-source-inputs-empty)]
    (for [i (iterator.range 0 inputs.indexes.len)]
      (let
        [index : (& inputs PackageSourceIndex)
          (& (array-ref inputs.indexes.slots i))]
        (source_indexes.push-ref!
          (&mut out.indexes)
          (PackageSourceIndex
            (string.copy (& index.root))
            (string.copy (& index.digest))
            (blob_map.clone-map (& index.blobs))))))
    out))

(define (package-source-inputs-add!
  [inputs : (&mut PackageSourceInputs)]
  [root : (& str)]
  [digest : (& str)]
  [records : (& records codec.GitCheckoutInventory)]) : unit
  (let
    [canonical-root (fs.path-normalize root)]
    (for [i (iterator.range 0 inputs.indexes.len)]
      (when
        (string.eq
          (& (array-ref inputs.indexes.slots i).root)
          (& canonical-root))
        (return unit)))
    (let
      [blobs : blob_map.Map
        (blob_map.with-capacity (array-length records.entries))]
      (for [i (iterator.range 0 (array-length records.entries))]
        (let
          [entry : (& records codec.GitInventoryEntry)
            (& (array-ref records.entries i))]
          (match (& entry.kind)
            [(Directory) unit]
            [(or (Regular) (Executable))
              (blob_map.insert-ref!
                (&mut blobs)
                (string.copy (& entry.path))
                (string.copy (& entry.object-id)))])))
      (source_indexes.push-ref!
        (&mut inputs.indexes)
        (PackageSourceIndex canonical-root (string.copy digest) blobs)))))

(define (package-source-inputs-restore!
  [inputs : (&mut PackageSourceInputs)]
  [root : (& str)]
  [digest : (& str)]) : ResultPackageCacheProof
  (let
    [encoded
      (try
        (package-cache-read-proof-file
          root
          (& inventory.package-cache-inventory-name)))]
    (unless
      (and
        (= (string.string-length digest) 64)
        (string.eq (inventory.package-inventory-digest (& encoded)) digest))
      (return (Err "build: worker checkout inventory digest mismatch")))
    (match (codec.git-inventory-decode (& encoded))
      [(Err message) (Err message)]
      [(Ok records)
        (package-source-inputs-add! inputs root digest (& records))
        (Ok "")])))

(defenum PackageSourceMembership
  (OutsideCheckout)
  (Untracked)
  (Tracked String))

(define (package-source-index-member
  [index : (& PackageSourceIndex)]
  [relative : (& str)]) : PackageSourceMembership
  (match (blob_map.get-borrowed (& index.blobs) relative)
    [(LookupMissing) Untracked]
    [(LookupFound id) (Tracked id)]))

(define (package-source-blob-matches? [id : (& str)] [source : (& str)]) : bool
  (match (inventory.package-inventory-object-id
    (&
      (if (= (string.string-length id) 20)
        git.GitObjectFormat.Sha1
        git.GitObjectFormat.Sha256))
    (Blob)
    source)
    [(Ok observed) (string.eq (& observed.binary) id)]
    [_ false]))

(defenum PackageCachePinKind
  (Rev)
  (Tag)
  (Branch))

(defstruct PackageCacheRemoteSpec
  (url String)
  (pin-kind PackageCachePinKind)
  (pin-value String))

(defstruct PackageCacheKey
  (url String)
  (commit String))

(defenum ResultPackageCacheRemoteSpec
  (Ok PackageCacheRemoteSpec)
  (Err String))

(defenum ResultPackageCacheKey
  (Ok PackageCacheKey)
  (Err String))

(defenum PackageCacheEntryState
  (Miss String)
  (CompleteHit PackageVerifiedInventory)
  (PartialOrCorrupt String String))

(define package-cache-version : String
  "v2")

;; Exact Git object IDs are lowercase SHA-1 or SHA-256 hex, never ref names
;; or abbreviations. Admission and checked-out HEADs use the same contract.
(define (package-cache-canonical-commit? [commit : (& commit str)])
  (:cold) : bool
  (let
    [n : i64 (string.string-length commit)]
    (when (not (or (= n 40) (= n 64))) (return false))
    (for [i (iterator.range 0 n)]
      (let
        [c : char (string.string-ref commit i)]
        (when
          (not (or (and (>= c '0') (<= c '9')) (and (>= c 'a') (<= c 'f'))))
          (return false))))
    true))

(define (package-cache-pin-kind-name [kind : PackageCachePinKind])
  (:cold) : String
  (match kind
    [(Rev) "rev"]
    [(Tag) "tag"]
    [(Branch) "branch"]))

(define (package-cache-pin-kind-eq?
  [left : PackageCachePinKind]
  [right : PackageCachePinKind])
  (:cold) : bool
  (match left
    [(Rev)
      (match right
        [(Rev) true]
        [_ false])]
    [(Tag)
      (match right
        [(Tag) true]
        [_ false])]
    [(Branch)
      (match right
        [(Branch) true]
        [_ false])]))

(defenum ResultPackageCachePinKind
  (Ok PackageCachePinKind)
  (Err String))

(define (package-cache-unversioned-root [package-root : (& package-root str)])
  (:cold) : String
  (let
    [target : String
      (fs.path-join-owned-pair (string.copy package-root) "target")]
    [typelisp : String (fs.path-join-owned-pair target "typelisp")]
    [cache : String (fs.path-join-owned-pair typelisp "cache")]
    (fs.path-join-owned-pair cache "packages")))

(define (package-cache-default-root [package-root : (& package-root str)])
  (:cold) : String
  (let
    [root : String (package-cache-unversioned-root package-root)]
    (fs.path-join-owned-pair root (string.copy (& package-cache-version)))))

(define (package-cache-git-dir [root : (& str)]) : String
  (fs.path-join root "git"))

(define (package-cache-entry-component [key : (& PackageCacheKey)])
  (:cold) : String
  (let
    [identity : String (string.concat3-borrowed (& key.url) "#" (& key.commit))]
    (match (sha256.digest (byte_buf.str-as-bytes (& identity)))
      [(Sha256FinalizeOk digest) (sha256.to-hex (& digest))]
      [_ (io.panic "could not hash package cache key")])))

(define (package-cache-entry-path [root : (& str)] [key : (& PackageCacheKey)])
  (:cold) : String
  (fs.path-join
    (& (package-cache-git-dir root))
    (& (package-cache-entry-component key))))

(define (package-cache-staging-root [root : (& root str)])
  (:cold) : String
  (fs.path-join-owned-pair (string.copy root) "_staging"))

(define (package-cache-metadata-path [entry-path : (& entry_path str)])
  (:cold) : String
  (fs.path-join-owned-pair
    (string.copy entry-path)
    (string.copy (& inventory.package-cache-metadata-name))))

(define (package-cache-complete-marker-path [entry-path : (& entry_path str)])
  (:cold) : String
  (fs.path-join-owned-pair
    (string.copy entry-path)
    (string.copy (& inventory.package-cache-complete-marker-name))))

(define (package-cache-metadata-content
  [key : (& key PackageCacheKey)]
  [digest : (& str)])
  (:cold) : String
  (let
    [url : String (string.copy (& key.url))]
    [commit : String (string.copy (& key.commit))]
    (str_cat.str-cat
      "typelisp-package-cache-v2\nurl="
      url
      "\ncommit="
      commit
      "\ninventory-sha256="
      (string.copy digest)
      "\n")))

(define (package-cache-complete-marker-content)
  (:cold) : String
  "typelisp-package-cache-v2 complete\n")

(defenum ResultPackageCacheProof
  (Ok String)
  (Err String))

(define (package-cache-read-proof-file [root : (& str)] [name : (& str)])
  (:cold) : ResultPackageCacheProof
  (let
    [path : String (fs.path-join root name)]
    (match (fs.try-file-kind-no-follow (& path))
      [(OkFsFileKind kind)
        (unless
          (fs.file-kind-regular? kind)
          (return
            (Err (str_cat.str-cat "invalid checkout file " (string.copy name)))))]
      [_
        (return
          (Err (str_cat.str-cat "missing checkout file " (string.copy name))))])
    (match (io.try-read-file (& path))
      [(OkIoBytes contents) (Ok (byte_buf.to-string contents))]
      [(ErrIoBytes error) (Err (io.error-message error))])))

(define (package-cache-manifest-regular? [entry : (& str)])
  (:cold) : bool
  (match (fs.try-file-kind-no-follow (& (fs.path-join entry "typelisp.pkg")))
    [(OkFsFileKind kind) (fs.file-kind-regular? kind)]
    [_ false]))

(defstruct PackageVerifiedInventory
  (records codec.GitCheckoutInventory)
  (digest String))

(defenum ResultPackageVerifiedInventory
  (Ok PackageVerifiedInventory)
  (Err String))

(define (package-cache-verify-entry
  [entry-path : (& str)]
  [key : (& PackageCacheKey)])
  (:cold) : ResultPackageVerifiedInventory
  (unless
    (inventory.package-inventory-directory? entry-path)
    (return (Err "checkout inventory: cache root is not a physical directory")))
  (unless
    (package-cache-manifest-regular? entry-path)
    (return (Err "checkout inventory: missing regular typelisp.pkg")))
  (let
    [marker
      (try
        (package-cache-read-proof-file
          entry-path
          (& inventory.package-cache-complete-marker-name)))]
    (unless
      (string.eq (& marker) (package-cache-complete-marker-content))
      (return (Err "completion marker mismatch")))
    (let
      [metadata
        (try
          (package-cache-read-proof-file
            entry-path
            (& inventory.package-cache-metadata-name)))]
      [encoded
        (try
          (package-cache-read-proof-file
            entry-path
            (& inventory.package-cache-inventory-name)))]
      [digest : String (inventory.package-inventory-digest (& encoded))]
      (unless
        (and
          (> (string.string-length (& digest)) 0)
          (string.eq
            (& metadata)
            (package-cache-metadata-content key (& digest))))
        (return (Err "metadata or inventory digest mismatch")))
      (let
        [raw
          (try
            (package-cache-read-proof-file
              entry-path
              (& inventory.package-cache-commit-proof-name)))]
        [decoded
          (match (codec.git-inventory-decode (& encoded))
            [(Ok value) value]
            [(Err message) (return (Err message))])]
        (match (inventory.package-inventory-verify
          entry-path
          (& key.commit)
          (& raw)
          (& decoded))
          [(Ok _) (Ok (PackageVerifiedInventory decoded digest))]
          [(Err message) (Err message)])))))

(defenum PackageCacheMetadataState
  (MetadataComplete)
  (MetadataReadFailure io.IoError)
  (MarkerReadFailure io.IoError)
  (InvalidMetadata))

(define (package-cache-slot-component? [value : (& str)]) : bool
  (and
    (= (string.string-length value) 64)
    (package-cache-canonical-commit? value)))

(define (package-cache-metadata-digest
  [text : (& str)]
  [key : (& PackageCacheKey)]) : String
  (let
    [end (string.string-length text)]
    (when (< end 65) (return ""))
    (let
      [digest (string.substring text (- end 65) 64)]
      (if (and
        (package-cache-slot-component? (& digest))
        (string.eq text (package-cache-metadata-content key (& digest))))
        digest
        ""))))

;; A query checks the metadata record and marker. The inventory, commit proof,
;; and checkout are inputs to build admission.
(define (package-cache-read-entry
  [metadata-path : (& str)]
  [marker-path : (& str)]
  [key : (& PackageCacheKey)])
  (:cold) : PackageCacheMetadataState
  (match (io.try-read-file metadata-path)
    [(ErrIoBytes error) (MetadataReadFailure error)]
    [(OkIoBytes metadata)
      (if (string.eq
        (package-cache-metadata-digest (& (byte_buf.to-string metadata)) key)
        "")
        (InvalidMetadata)
        (match (io.try-read-file marker-path)
          [(ErrIoBytes error) (MarkerReadFailure error)]
          [(OkIoBytes marker)
            (if (string.eq
              (byte_buf.to-string marker)
              (package-cache-complete-marker-content))
              (MetadataComplete)
              (InvalidMetadata))]))]))

;; The slot name is opaque. Recover its commit only when regular metadata
;; identifies the same slot and satisfies the current metadata schema.
(define (package-cache-observed-orphan-commit
  [entry : (& str)]
  [slot : (& str)])
  (:cold) : String
  (let
    [text
      (match (package-cache-read-proof-file
        entry
        (& inventory.package-cache-metadata-name))
        [(Ok value) value]
        [(Err _) (return "")])]
    [url-start (string.string-length "typelisp-package-cache-v2\nurl=")]
    [url-end (string.index-of-byte (& text) url-start (cast '\n' : u8))]
    [commit-start (+ url-end (string.string-length "\ncommit="))]
    [commit-end (string.index-of-byte (& text) commit-start (cast '\n' : u8))]
    (unless (and (> url-end url-start) (> commit-end commit-start)) (return ""))
    (let
      [key
        (PackageCacheKey
          (string.substring (& text) url-start (- url-end url-start))
          (string.substring (& text) commit-start (- commit-end commit-start)))]
      (if (and
        (package-cache-canonical-commit? (& key.commit))
        (not (string.eq (package-cache-metadata-digest (& text) (& key)) ""))
        (string.eq (package-cache-entry-component (& key)) slot))
        (string.copy (& key.commit))
        ""))))

(define (package-cache-entry-state
  [entry-path : (& entry_path str)]
  [key : (& key PackageCacheKey)])
  (:cold) : PackageCacheEntryState
  (match (fs.try-file-kind-no-follow entry-path)
    [(OkFsFileKind _)
      (match (package-cache-verify-entry entry-path key)
        [(Ok inventory) (CompleteHit inventory)]
        [(Err reason) (PartialOrCorrupt (string.copy entry-path) reason)])]
    [(ErrFsFileKind _) (Miss (string.copy entry-path))]))

(define (package-cache-then-mkdir [result : io.ResultIoUnit] [path : String])
  (:cold) : io.ResultIoUnit
  (let
    [_ (try result)]
    (fs.try-mkdir-if-missing (& path))))

(define (package-cache-prepare-entry-parents [root : (& str)])
  (:cold) : io.ResultIoUnit
  (package-cache-then-mkdir
    (fs.try-mkdir-if-missing root)
    (package-cache-git-dir root)))

(define (package-cache-finalize-staged
  [staged-path : String]
  [entry-path : (& entry-path str)])
  (:cold) : io.ResultIoUnit
  (fs.try-rename (& staged-path) entry-path))

(define (package-cache-write-file
  [root : (& str)]
  [name : (& str)]
  [contents : (& str)])
  (:cold) : io.ResultIoUnit
  (io.try-write-file
    (& (fs.path-join root name))
    (byte_buf.str-as-bytes contents)))

(define (package-cache-write-complete-marker
  [entry-path : (& str)]
  [key : (& PackageCacheKey)]
  [raw : (& str)]
  [encoded : (& str)])
  (:cold) : io.ResultIoUnit
  (let
    [digest : String (inventory.package-inventory-digest encoded)]
    [metadata : String (package-cache-metadata-content key (& digest))]
    [marker : String (package-cache-complete-marker-content)]
    [_
      (try
        (package-cache-write-file
          entry-path
          (& inventory.package-cache-commit-proof-name)
          raw))]
    [_
      (try
        (package-cache-write-file
          entry-path
          (& inventory.package-cache-inventory-name)
          encoded))]
    [_
      (try
        (package-cache-write-file
          entry-path
          (& inventory.package-cache-metadata-name)
          (& metadata)))]
    (package-cache-write-file
      entry-path
      (& inventory.package-cache-complete-marker-name)
      (& marker))))

;; The stage was created exclusively for this fetch. Dispose of its contents
;; without following filesystem links, including Git's private metadata.
(define (package-cache-remove-stage [path : (& str)])
  (:cold) : io.ResultIoUnit
  (match (fs.try-file-kind-no-follow path)
    [(ErrFsFileKind _) (OkIoUnit)]
    [(OkFsFileKind kind)
      (if (fs.file-kind-directory? kind)
        (match (fs.try-read-dir path)
          [(ErrIoStringVector error) (ErrIoUnit error)]
          [(OkIoStringVector entries)
            (for [i (iterator.range 0 (fs.string-vector-len (& entries)))]
              (let
                [name : String (fs.string-vector-get (& entries) i "")]
                [_
                  (try
                    (package-cache-remove-stage
                      (& (fs.path-join path (& name)))))]
                unit))
            (fs.try-remove-dir path)])
        (match (fs.try-remove-file path)
          [(OkIoUnit) (OkIoUnit)]
          [(ErrIoUnit error)
            (if (fs.file-kind-other? kind)
              (fs.try-remove-dir path)
              (cfg
                windows
                (match error
                  [(IoPermissionDenied _) (fs.try-remove-read-only-file path)]
                  [_ (ErrIoUnit error)])
                (ErrIoUnit error)))]))]))