;; package_cache_core.tl - Deterministic package cache layout helpers.
;;
;; This module plans local cache entries for normalized remote package
;; dependencies and classifies existing entries as reusable, missing, or
;; partial/corrupt. It does not fetch, resolve tag/branch pins, or update
;; lockfiles itself; build_cli_core.tl consumes these helpers for package build
;; cache reuse/refetch and lockfile integration.
(import package_cache_inventory as inventory)
(import git_checkout_inventory_core as codec)
(import stdlib.iterator)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.fs)
(import stdlib.byte_buf)
(import stdlib.io)
(import stdlib.string)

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
  (CompleteHit String)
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

(define (package-cache-safe-code? [code : i64])
  (:cold) : bool
  (or
    (and (>= code 48) (<= code 57))
    (and (>= code 65) (<= code 90))
    (and (>= code 97) (<= code 122))
    (= code 45)
    (= code 95)))

(define (package-cache-hex-digit [value : i64])
  (:cold) : String
  (cond
    [(= value 0) "0"]
    [(= value 1) "1"]
    [(= value 2) "2"]
    [(= value 3) "3"]
    [(= value 4) "4"]
    [(= value 5) "5"]
    [(= value 6) "6"]
    [(= value 7) "7"]
    [(= value 8) "8"]
    [(= value 9) "9"]
    [(= value 10) "a"]
    [(= value 11) "b"]
    [(= value 12) "c"]
    [(= value 13) "d"]
    [(= value 14) "e"]
    [else "f"]))

(define (package-cache-escape-code [code : i64])
  (:cold) : String
  (let
    [byte : i64 (% code 256)]
    [hi : i64 (/ byte 16)]
    [lo : i64 (% byte 16)]
    (str_cat.str-cat
      "_x"
      (package-cache-hex-digit hi)
      (package-cache-hex-digit lo)
      "_")))

(define (package-cache-escape-component [text : (& text str)])
  (:cold) : String
  (let
    [n : i64 (string.string-length text)]
    [out : String ""]
    (for [i (iterator.range 0 n)]
      (let
        [code : i64 (cast (string.string-ref text i) : i64)]
        (if (package-cache-safe-code? code)
          (set! out (str_cat.str-cat out (string.substring text i 1) ""))
          (set! out (str_cat.str-cat out (package-cache-escape-code code) "")))))
    out))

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

(define (package-cache-entry-url-dir
  [root : (& root str)]
  [key : (& key PackageCacheKey)])
  (:cold) : String
  (let
    [git-dir : String (fs.path-join-owned-pair (string.copy root) "git")]
    [url-dir : String (package-cache-escape-component (& key.url))]
    (fs.path-join-owned-pair git-dir url-dir)))

(define (package-cache-entry-rev-dir
  [root : (& root str)]
  [key : (& key PackageCacheKey)])
  (:cold) : String
  (let
    [url-dir : String (package-cache-entry-url-dir root key)]
    (fs.path-join-owned-pair url-dir "rev")))

(define (package-cache-entry-path
  [root : (& root str)]
  [key : (& key PackageCacheKey)])
  (:cold) : String
  (let
    [rev-dir : String (package-cache-entry-rev-dir root key)]
    [commit-dir : String (package-cache-escape-component (& key.commit))]
    (fs.path-join-owned-pair rev-dir commit-dir)))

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

(define (package-cache-verify-entry
  [entry-path : (& str)]
  [key : (& PackageCacheKey)])
  (:cold) : ResultPackageCacheProof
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
          [(Ok _) (Ok (string.copy entry-path))]
          [(Err message) (Err message)])))))

(define (package-cache-entry-state
  [entry-path : (& entry_path str)]
  [key : (& key PackageCacheKey)])
  (:cold) : PackageCacheEntryState
  (match (fs.try-file-kind-no-follow entry-path)
    [(OkFsFileKind _)
      (match (package-cache-verify-entry entry-path key)
        [(Ok _) (CompleteHit (string.copy entry-path))]
        [(Err reason) (PartialOrCorrupt (string.copy entry-path) reason)])]
    [(ErrFsFileKind _) (Miss (string.copy entry-path))]))

(define (package-cache-then-mkdir [result : io.ResultIoUnit] [path : String])
  (:cold) : io.ResultIoUnit
  (let
    [_ (try result)]
    (fs.try-mkdir-if-missing (& path))))

(define (package-cache-prepare-entry-parents
  [root : (& root str)]
  [key : (& key PackageCacheKey)])
  (:cold) : io.ResultIoUnit
  (let
    [git-dir : String (fs.path-join-owned-pair (string.copy root) "git")]
    [url-dir : String (package-cache-entry-url-dir root key)]
    [rev-dir : String (package-cache-entry-rev-dir root key)]
    (package-cache-then-mkdir
      (package-cache-then-mkdir
        (package-cache-then-mkdir (fs.try-mkdir-if-missing root) git-dir)
        url-dir)
      rev-dir)))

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
              (ErrIoUnit error))]))]))