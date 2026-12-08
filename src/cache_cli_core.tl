;; Read-only queries of the selected package's versioned remote cache.
(import build_cli_core as build)
(import cli_event_core as events)
(import cli_option_core as cli)
(import compiler_load as load)
(import compiler_target_cfg_core as target_cfg)
(import package_cache_core as cache)
(import package_cache_inventory as inventory)
(import package_cache_prune as prune)
(import package_dep_core)
(import package_lock_core as lock)
(import stdlib.byte_buf)
(import stdlib.crypto_sha256 as sha256)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.sort)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.string)
(import stdlib.vector)
(import (sort.vec String) as name_sort)
(import (vector.vector String) as names)
(import (vector.vector lock.PackageLockEntry core) as lock_entries)

(define (cache-cli-options) : String
  "--manifest-path <path> --apply")

(define (cache-command? [name : (& str)]) : bool
  (or
    (string.eq name "location")
    (string.eq name "status")
    (string.eq name "verify")
    (string.eq name "prune")
    (string.eq name "restore")
    (string.eq name "purge")))

(define (cache-query-error [message : (& str)]) : i64
  (events.report-error message)
  1)

(define (cache-quoted [value : (& str)]) : String
  (events.quoted-text value))

(define (cache-text-field
  [out : (&mut events.EventRecord)]
  [field : (& str)]
  [value : (& str)]) : unit
  (events.field out field)
  (events.append out (cache-quoted value)))

(define (cache-path-field
  [out : (&mut events.EventRecord)]
  [field : (& str)]
  [path : (& str)]) : unit
  (events.field out field)
  (events.append out (events.quoted-cache-path path)))

(define (cache-root-report
  [root : (& str)]
  [manifest : (& str)]
  [origin : (& str)]) : unit
  (if (events.machine?)
    (let
      [out : events.EventRecord (events.begin-record "cache-location")]
      (cache-path-field (&mut out) "root" root)
      (cache-path-field (&mut out) "manifest_path" manifest)
      (events.string-field (&mut out) "origin" origin)
      (events.finish-record! out))
    (io.print-format
      "cache root {} ({})\nmanifest {}\n"
      (events.quoted-cache-path root)
      (string.copy origin)
      (events.quoted-cache-path manifest))))

(define (cache-lock-report [path : (& str)] [state : (& str)]) : unit
  (if (events.machine?)
    (let
      [out : events.EventRecord (events.begin-record "cache-lock")]
      (cache-path-field (&mut out) "path" path)
      (events.string-field (&mut out) "state" state)
      (events.finish-record! out))
    (io.print-format
      "lock {} ({})\n"
      (events.quoted-cache-path path)
      (string.copy state))))

(define (cache-inventory-error [scope : (& str)] [message : (& str)]) : bool
  (if (events.machine?)
    (let
      [out : events.EventRecord (events.begin-record "cache-inventory-error")]
      (events.string-field (&mut out) "scope" scope)
      (events.string-field (&mut out) "message" message)
      (events.finish-record! out))
    (io.print-format
      "inventory {}: {}\n"
      (string.copy scope)
      (string.copy message)))
  false)

;; All public remote names use the normalized GitHub owner/repo.git form.
;; Handwritten locks may contain any remote string. Use a digest even when
;; the remote must be hidden so distinct declarations remain distinguishable.
(define (cache-id [value : (& str)]) : String
  (match (sha256.digest (byte_buf.str-as-bytes value))
    [(Sha256FinalizeOk digest) (sha256.to-hex (& digest))]
    [_ (io.panic "could not hash cache query identity")]))

(define (cache-public-remote? [url : (& str)]) : bool
  (let
    [prefix "https://github.com/"]
    [start (string.string-length (& prefix))]
    [end (string.string-length url)]
    [slash (string.index-of-byte url start (cast '/' : u8))]
    (and
      (string.is-string-prefix-at url (& prefix) 0)
      (> slash start)
      (> end (+ slash 5))
      (string.is-string-prefix-at url ".git" (- end 4))
      (load.compiler-load-github-component-valid?
        (string.substring-view url start (- slash start)))
      (load.compiler-load-github-component-valid?
        (string.substring-view url (+ slash 1) (- end (+ slash 5)))))))

(define (cache-display-slot [component : (& str)]) : String
  (fs.path-join "git" component))

(define (cache-public-pin [value : (& str)]) : String
  (if (or
    (string.contains value "@")
    (string.contains value ":")
    (string.contains value "?")
    (string.contains value "%"))
    "<redacted>"
    (string.copy value)))

(defstruct CacheObservation
  (state String)
  (detail String)
  (size-bytes i64))

(define (cache-observation-report
  [observation : (& CacheObservation)]
  [slot : (& str)]
  [slot-id : (& str)]
  [entry : (& lock.PackageLockEntry)]
  [orphan : bool]) : unit
  (let
    [kind : String
      (if orphan
        "cache-orphan"
        "cache-reference")]
    [pin-kind : String
      (cache.package-cache-pin-kind-name
        (lock.package-lock-pin-kind-copy (& entry.pin-kind)))]
    [remote : String
      (if (cache-public-remote? (& entry.url))
        (string.copy (& entry.url))
        "<redacted-remote>")]
    [remote-id : String
      (if orphan
        ""
        (cache-id (& entry.url)))]
    [pin : String (cache-public-pin (& entry.pin-value))]
    [integrity : String
      (if (string.eq (& observation.state) "verified")
        "verified"
        "unverified")]
    [detail : String
      (if (string.eq (& observation.detail) "")
        ""
        (events.quoted-cache-path (& observation.detail)))]
    (if (events.machine?)
      (let
        [out : events.EventRecord (events.begin-record (& kind))]
        (events.string-field (&mut out) "path" slot)
        (events.string-field (&mut out) "slot_id" slot-id)
        (events.string-field (&mut out) "commit" (& entry.commit))
        (unless
          orphan
          (events.string-field (&mut out) "dependency" (& entry.alias))
          (events.string-field (&mut out) "remote" (& remote))
          (events.string-field (&mut out) "remote_id" (& remote-id))
          (events.string-field (&mut out) "pin_kind" (& pin-kind))
          (cache-text-field (&mut out) "pin_value" (& pin)))
        (events.string-field (&mut out) "state" (& observation.state))
        (events.string-field (&mut out) "integrity" (& integrity))
        (events.field (&mut out) "detail")
        (events.append
          (&mut out)
          (if (string.eq (& detail) "")
            "null"
            detail))
        (if (< observation.size-bytes 0)
          (begin
            (events.field (&mut out) "size_bytes")
            (events.append (&mut out) "null"))
          (events.int-field (&mut out) "size_bytes" observation.size-bytes))
        (events.finish-record! out))
      (begin
        (if orphan
          (io.print "orphan ")
          (io.print-format
            "reference {} {} (remote {}) {}={} "
            (string.copy (& entry.alias))
            (cache-quoted (& remote))
            remote-id
            pin-kind
            (cache-quoted (& pin))))
        (io.print-format
          "{} (slot {}) {} [integrity {}, size {}]\n"
          (cache-quoted slot)
          (string.copy slot-id)
          (string.copy (& observation.state))
          integrity
          (if (< observation.size-bytes 0)
            "unavailable"
            (str_cat.str-cat
              (string.int->string observation.size-bytes)
              " bytes")))
        (unless
          (string.eq (& detail) "")
          (io.print-format
            "  {}\n"
            (string.substring
              (& detail)
              1
              (- (string.string-length (& detail)) 2))))))))

;; Directory reads and size probes are best-effort observations. Do not follow
;; links below the cache root or count special nodes. Negative means unavailable.
(define (cache-entry-size [path : (& str)] [depth : i64]) : i64
  (when (<= depth 0) (return -1))
  (match (fs.try-file-metadata-no-follow path)
    [(OkFsMetadata metadata)
      (match metadata.kind
        [(FsFileOther) (return 0)]
        [(FsFileRegular) (return metadata.size)]
        [(FsFileDirectory) unit])]
    [_ (return -1)])
  (match (fs.try-read-dir path)
    [(OkIoStringVector entries)
      (let
        [total : i64 0]
        (for [name (& entries.items)]
          (unless (cache-child-name? name (fs.windows?)) (return -1))
          (let
            [size : i64
              (cache-entry-size
                (&
                  (if (fs.windows?)
                    (fs.path-join path name)
                    (str_cat.str-cat-scoped path "/" name)))
                (- depth 1))]
            (when
              (or (< size 0) (> size (- 9223372036854775807 total)))
              (return -1))
            (+= total size)))
        total)]
    [_ -1]))

(define (cache-child-name? [name : (& str)] [reject-backslash? : bool]) : bool
  (not
    (or
      (string.eq name "")
      (string.eq name ".")
      (string.eq name "..")
      (string.contains name "/")
      (and reject-backslash? (string.contains name "\\")))))

(define (cache-regular-file? [path : (& str)]) : bool
  (match (fs.try-file-kind-no-follow path)
    [(OkFsFileKind (FsFileRegular)) true]
    [_ false]))

(define (cache-file-problem
  [path : (& str)]
  [missing : String]
  [invalid : String]) : String
  (match (fs.try-file-kind-no-follow path)
    [(OkFsFileKind (FsFileRegular)) ""]
    [(ErrFsFileKind error)
      (if (io.error-not-found? error)
        missing
        invalid)]
    [_ invalid]))

(define (cache-observe-metadata
  [path : (& str)]
  [key : (& cache.PackageCacheKey)]
  [size : i64]) : CacheObservation
  (let
    [metadata : String (cache.package-cache-metadata-path path)]
    [marker : String (cache.package-cache-complete-marker-path path)]
    (match (fs.try-file-kind-no-follow (& metadata))
      [(OkFsFileKind (FsFileRegular)) unit]
      [(OkFsFileKind _)
        (return (CacheObservation "corrupt" "invalid metadata file" size))]
      [(ErrFsFileKind error)
        (return
          (if (io.error-not-found? error)
            (CacheObservation "partial" "missing metadata" size)
            (CacheObservation "unavailable" "could not stat metadata" size)))])
    (match (fs.try-file-kind-no-follow (& marker))
      [(OkFsFileKind (FsFileRegular)) unit]
      [(OkFsFileKind _)
        (return (CacheObservation "corrupt" "invalid completion marker" size))]
      [(ErrFsFileKind error)
        (return
          (if (io.error-not-found? error)
            (CacheObservation "partial" "missing completion marker" size)
            (CacheObservation
              "unavailable"
              "could not stat completion marker"
              size)))])
    (match (cache.package-cache-read-entry (& metadata) (& marker) key)
      [(MetadataComplete)
        (match (cache.package-cache-check-regular
          (& (fs.path-join path "typelisp.pkg"))
          "typelisp.pkg")
          [(Ok _) (CacheObservation "metadata-complete" "" size)]
          [(Err failure)
            (if failure.unavailable
              (CacheObservation
                "unavailable"
                "could not stat cached manifest"
                size)
              (CacheObservation
                "corrupt"
                "missing or invalid cached manifest"
                size))])]
      [(MetadataReadFailure _)
        (CacheObservation "unavailable" "could not read metadata" size)]
      [(MarkerReadFailure _)
        (CacheObservation "unavailable" "could not read completion marker" size)]
      [(InvalidMetadata)
        (CacheObservation "corrupt" "invalid cache metadata or marker" size)])))

(define (cache-verification-detail [failure : (& inventory.VerificationError)]) : String
  (if (string.contains
    (& (events.quoted-cache-path (& failure.path)))
    "<redacted-remote>")
    (inventory.verification-message failure "<redacted-remote>")
    (inventory.verification-message failure (& failure.path))))

(define (cache-verify-directory
  [path : (& str)]
  [key : (& cache.PackageCacheKey)]) : CacheObservation
  ;; Publishers replace a slot via directory renames. Bound the shared proof
  ;; by the identity of the published directory without acquiring its lock.
  (let
    [before
      (match (fs.file-identity path)
        [(OkFsFileIdentity identity) identity]
        [_
          (return
            (CacheObservation "unavailable" "could not identify entry" -1))])]
    [size : i64 (cache-entry-size path 256)]
    [metadata (cache-observe-metadata path key size)]
    [observation : CacheObservation
      (if (string.eq (& metadata.state) "metadata-complete")
        (let
          [proof : (Tuple String String)
            (with-scratch
              (match (cache.package-cache-verify-entry path key)
                [(Ok _) (tuple "verified" "")]
                [(Err failure)
                  (tuple
                    (if failure.unavailable
                      "unavailable"
                      "corrupt")
                    (cache-verification-detail (& failure)))]))]
          (CacheObservation (tuple-ref proof 0) (tuple-ref proof 1) size))
        metadata)]
    (match (fs.file-identity path)
      [(OkFsFileIdentity after)
        (when
          (and
            (= before.device after.device)
            (= before.file after.file)
            (match (fs.try-file-kind-no-follow path)
              [(OkFsFileKind (FsFileDirectory)) true]
              [_ false]))
          (return observation))]
      [_ unit])
    (CacheObservation
      "unavailable"
      "cache entry changed during verification"
      -1)))

(define (cache-observe-entry
  [path : (& str)]
  [key : (& cache.PackageCacheKey)]
  [orphan : bool]
  [verify : bool]) : CacheObservation
  (match (fs.try-file-kind-no-follow path)
    [(OkFsFileKind (FsFileDirectory))
      (when verify (return (cache-verify-directory path key)))
      (let
        [size : i64 (cache-entry-size path 256)]
        (cond
          [(< size 0)
            (CacheObservation "unavailable" "could not measure entry" -1)]
          [orphan (CacheObservation "unreferenced" "" size)]
          [else (cache-observe-metadata path key size)]))]
    [(OkFsFileKind _)
      (CacheObservation "corrupt" "entry is not a directory" -1)]
    [(ErrFsFileKind error)
      (if (and (not orphan) (io.error-not-found? error))
        (CacheObservation "missing" "" -1)
        (CacheObservation "unavailable" "could not stat entry" -1))]))

(defenum CacheDirectory
  (Missing)
  (Present)
  (Unavailable))

(define (cache-directory [path : (& str)]) : CacheDirectory
  (match (fs.try-file-kind-no-follow path)
    [(OkFsFileKind (FsFileDirectory)) (Present)]
    [(ErrFsFileKind error)
      (if (io.error-not-found? error)
        (Missing)
        (Unavailable))]
    [_ (Unavailable)]))

(define (cache-report-references
  [root-state : CacheDirectory]
  [git : (& str)]
  [entries : (& refs lock_entries.Vec)]
  [referenced : (&mut names.Vec)]
  [verify : bool]) : bool
  (let
    [git-state
      (match root-state
        [(Present) (cache-directory git)]
        [(Missing) (Missing)]
        [(Unavailable) (Unavailable)])]
    [host : String
      (target_cfg.compiler-target-name (target_cfg.compiler-target-cfg-host))]
    [ok : bool true]
    [view : (& refs (Slice lock.PackageLockEntry)) (lock_entries.view entries)]
    (for [index (iterator.range 0 (array-length view))]
      (let
        [entry : (& refs lock.PackageLockEntry) (& (array-ref view index))]
        [key
          (cache.PackageCacheKey
            (string.copy (& entry.url))
            (string.copy (& entry.commit)))]
        [component (cache.package-cache-entry-component (& key))]
        [slot (cache-display-slot (& component))]
        [observed : CacheObservation
          (match git-state
            [(Missing) (CacheObservation "missing" "" -1)]
            [(Unavailable)
              (CacheObservation
                "unavailable"
                "cannot access cache Git directory"
                -1)]
            [(Present)
              (cache-observe-entry
                (& (fs.path-join git (& component)))
                (& key)
                false
                verify)])]
        ;; A row this host never activates, even for tests, is never fetched.
        [observation : CacheObservation
          (if (or
            (not (string.eq (& observed.state) "missing"))
            (package_dep_core.package-dep-active?
              (& entry.activation)
              (package_dep_core.PackageDepContext.TestContext)
              (& host)))
            observed
            (CacheObservation "inactive" "" -1))]
        (names.push-ref! referenced (string.copy (& component)))
        (cache-observation-report
          (& observation)
          (& slot)
          (& component)
          entry
          false)
        (when
          (or
            (string.eq (& observation.state) "unavailable")
            (and
              verify
              (not (string.eq (& observation.state) "verified"))
              (not (string.eq (& observation.state) "inactive"))))
          (set! ok false))))
    ok))

(define (cache-slot-bookkeeping? [name : (& str)]) : bool
  (let
    [length (string.string-length name)]
    (unless
      (and
        (> length 64)
        (cache.package-cache-slot-component? (string.substring-view name 0 64)))
      (return false))
    (when
      (or
        (string.eq (string.substring-view name 64 (- length 64)) ".lock")
        (string.eq (string.substring-view name 64 (- length 64)) ".lease")
        (prune.generation-name? name))
      (return true))
    (unless
      (and (> length 73) (string.is-string-prefix-at name ".corrupt." 64))
      (return false))
    (for [index (iterator.range 73 length)]
      (let
        [digit : char (string.string-ref name index)]
        (unless (and (>= digit '0') (<= digit '9')) (return false))))
    true))

(define (cache-report-orphans [git : (& str)] [referenced : (& names.Vec)]) : bool
  (match (cache-directory git)
    [(Missing) true]
    [(Unavailable)
      (cache-inventory-error "git" "cannot access cache Git directory")]
    [(Present)
      (match (fs.try-read-dir git)
        [(ErrIoStringVector _)
          (cache-inventory-error "git" "cannot list cache Git directory")]
        [(OkIoStringVector entries)
          (let
            [sorted : fs.FsStringVector entries]
            [ok : bool true]
            (name_sort.sort! (&mut sorted.items) sort.string-less?)
            (for [name (& sorted.items)]
              (cond
                [(cache-slot-bookkeeping? name) unit]
                [(not (cache.package-cache-slot-component? name))
                  (set!
                    ok
                    (cache-inventory-error "git" "invalid cache slot name"))]
                [(not (names.contains? referenced name))
                  (let
                    [path (fs.path-join git name)]
                    [key (cache.PackageCacheKey "" "")]
                    [observation
                      (cache-observe-entry (& path) (& key) true false)]
                    [entry
                      (lock.PackageLockEntry
                        ""
                        ""
                        (Rev)
                        ""
                        (package_dep_core.package-dep-activation-default)
                        (if (string.eq (& observation.state) "unreferenced")
                          (cache.package-cache-observed-orphan-commit
                            (& path)
                            name)
                          ""))]
                    (cache-observation-report
                      (& observation)
                      (& (cache-display-slot name))
                      name
                      (& entry)
                      true)
                    (when
                      (string.eq (& observation.state) "unavailable")
                      (set! ok false)))]
                [else unit]))
            ok)])]))

(define (cache-inventory-report [state : CacheDirectory]) : unit
  (let
    [name : String
      (match state
        [(Missing) "missing"]
        [(Present) "present"]
        [(Unavailable) "unavailable"])]
    (if (events.machine?)
      (let
        [out : events.EventRecord (events.begin-record "cache-inventory")]
        (events.string-field (&mut out) "state" (& name))
        (events.finish-record! out))
      (io.print-format "cache inventory {}\n" name))))

(define (cache-inspect [root : (& str)] [directory : (& str)] [verify : bool]) : i64
  (let
    [path : String (build.build-package-lock-path (string.copy directory))]
    [git : String (fs.path-join root "git")]
    [root-state : CacheDirectory (cache-directory root)]
    [referenced : names.Vec (names.new)]
    [entries : lock_entries.Vec (lock_entries.new)]
    [lock-ok : bool true]
    (cache-inventory-report root-state)
    (unless
      (string.eq (cache-file-problem (& path) "" "invalid lock") "")
      (cache-lock-report (& path) "unavailable")
      (set!
        lock-ok
        (cache-inventory-error "lock" "lock is not a readable regular file"))
      (return 1))
    (match (lock.package-lock-observe (string.copy (& path)))
      [(Err _)
        (cache-lock-report (& path) "unavailable")
        (set! lock-ok (cache-inventory-error "lock" "cannot read package lock"))]
      [(Ok snapshot)
        (if snapshot.existed
          (match (lock.package-lock-parse (& snapshot.source))
            [(Ok parsed)
              (cache-lock-report (& path) "present")
              (set! entries parsed.entries)]
            [(Err _)
              (cache-lock-report (& path) "invalid")
              (set!
                lock-ok
                (cache-inventory-error
                  "lock"
                  "invalid package lock syntax or fields"))])
          (cache-lock-report (& path) "missing"))])
    (let
      [references-ok : bool
        (cache-report-references
          root-state
          (& git)
          (& entries)
          (&mut referenced)
          verify)]
      [inventory-ok : bool
        (match root-state
          [(Missing) true]
          [(Unavailable)
            (cache-inventory-error "root" "cannot access cache root")]
          [(Present)
            (if lock-ok
              (cache-report-orphans (& git) (& referenced))
              false)])]
      (if (and lock-ok references-ok inventory-ok)
        0
        1))))

;; Print `action subject detail` rows from a prune report.
(define (cache-prune-report [report : (& report prune.Report)]) : i64
  (let
    [text : (& report str) (& report.text)]
    [start : i64 0]
    (while (< start (string.string-length text))
      (let
        [end : i64 (string.index-of-byte text start (cast '\n' : u8))]
        [first : i64 (string.index-of-byte text start (cast ' ' : u8))]
        [second : i64 (string.index-of-byte text (+ first 1) (cast ' ' : u8))]
        [action : String (string.substring text start (- first start))]
        [subject : String
          (string.substring text (+ first 1) (- second (+ first 1)))]
        [detail : String
          (string.substring text (+ second 1) (- end (+ second 1)))]
        (if (events.machine?)
          (let
            [out : events.EventRecord (events.begin-record "cache-prune")]
            (events.string-field (&mut out) "action" (& action))
            (events.string-field (&mut out) "slot" (& subject))
            (cache-text-field (&mut out) "detail" (& detail))
            (events.finish-record! out))
          (io.print-format
            "{} {} {}\n"
            action
            (if (string.eq (& subject) "-")
              subject
              (cache-display-slot (& subject)))
            detail))
        (set! start (+ end 1))))
    (if report.ok
      0
      1)))

;; Prune plans from every declared lock row, never the active view.
(define (cache-lock-references [path : (& str)]) : names.Vec
  (let
    [referenced : names.Vec (names.new)]
    [entries : lock_entries.Vec
      (match (lock.package-lock-observe (string.copy path))
        [(Ok snapshot)
          (if snapshot.existed
            (match (lock.package-lock-parse (& snapshot.source))
              [(Ok parsed) parsed.entries]
              [(Err _) (lock_entries.new)])
            (lock_entries.new))]
        [(Err _) (lock_entries.new)])]
    [view : (& entries (Slice lock.PackageLockEntry))
      (lock_entries.view (& entries))]
    (for [index (iterator.range 0 (array-length view))]
      (let
        [entry : (& entries lock.PackageLockEntry) (& (array-ref view index))]
        [key
          (cache.PackageCacheKey
            (string.copy (& entry.url))
            (string.copy (& entry.commit)))]
        (names.push-ref!
          (&mut referenced)
          (cache.package-cache-entry-component (& key)))))
    referenced))

(define (cache-lock-readable? [path : (& str)]) : bool
  (and
    (string.eq (cache-file-problem path "" "invalid lock") "")
    (match (lock.package-lock-observe (string.copy path))
      [(Ok snapshot)
        (or
          (not snapshot.existed)
          (match (lock.package-lock-parse (& snapshot.source))
            [(Ok _) true]
            [(Err _) false]))]
      [(Err _) false])))

;; A dry run reads only. Apply holds the package-lock writer guard while it
;; rereads the lock and moves entries, so references cannot change meanwhile.
(define (cache-prune [root : (& str)] [directory : (& str)] [apply : bool]) : i64
  (let
    [path : String (build.build-package-lock-path (string.copy directory))]
    (unless
      (match (cache-directory root)
        [(Present) true]
        [_ false])
      (return 0))
    (unless
      apply
      (unless
        (cache-lock-readable? (& path))
        (return (cache-query-error "cache: cannot read package lock\n")))
      (return
        (cache-prune-report
          (&
            (prune.plan
              (& (cache.package-cache-git-dir root))
              (& (cache-lock-references (& path))))))))
    (let
      [guard : String
        (match (lock.package-lock-transaction-lock-path (& path))
          [(Ok guard) guard]
          [(Err message)
            (return
              (cache-query-error (& (str_cat.str-cat "cache: " message "\n"))))])]
      [held : fs.FsFileLock
        (match (lock.package-edit-acquire (& guard))
          [(Ok held) held]
          [(Err message)
            (return
              (cache-query-error (& (str_cat.str-cat "cache: " message "\n"))))])]
      [status : i64
        (match (lock.package-edit-recover (& guard) directory true)
          [(Err message)
            (cache-query-error (& (str_cat.str-cat "cache: " message "\n")))]
          [(Ok _)
            (if (cache-lock-readable? (& path))
              (cache-prune-report
                (&
                  (prune.run
                    root
                    (Apply (cache-lock-references (& path)))
                    prune.never-fails)))
              (cache-query-error "cache: cannot read package lock\n"))])]
      (match (lock.package-edit-release held)
        [(Ok _) status]
        [(Err message)
          (cache-query-error (& (str_cat.str-cat "cache: " message "\n")))]))))

(define (cache-run-from [start : i64] [count : i64]) : i64
  (let
    [command : String
      (if (< start count)
        (cli.cli-argv start)
        "")]
    (unless
      (cache-command? (& command))
      (return
        (cache-query-error
          "cache: expected 'location', 'status', 'verify', 'prune', 'restore' or 'purge'\n")))
    (let
      [args : cli.CliArgs
        (cli.cli-args "cache" (cache-cli-options) (+ start 1) count)]
      [selected : String ""]
      [apply : bool false]
      [token : String ""]
      (while (cli.cli-args-next! (&mut args))
        (cond
          [(string.eq (& args.name) "--manifest-path")
            (if (not (string.eq (& selected) ""))
              (cli.cli-args-fail!
                (&mut args)
                "cache: --manifest-path was provided more than once")
              (begin
                (set! selected (cli.cli-args-value (& args)))
                (when
                  (or (string.eq (& selected) "") (cli.cli-flag? (& selected)))
                  (cli.cli-args-fail!
                    (&mut args)
                    "cache: --manifest-path requires a path"))))]
          [(and
              (string.eq (& args.name) "--apply")
              (string.eq (& command) "prune"))
            (set! apply true)]
          [(cli.cli-flag? (& args.arg))
            (cli.cli-args-fail! (&mut args) "cache: unknown option")]
          [(and
              (string.eq (& token) "")
              (or
                (string.eq (& command) "restore")
                (string.eq (& command) "purge")))
            (set! token (string.copy (& args.arg)))]
          [else
            (cli.cli-args-fail!
              (&mut args)
              "cache: unexpected positional argument")]))
      (when
        (and
          (not args.failed)
          (string.eq (& token) "")
          (or (string.eq (& command) "restore") (string.eq (& command) "purge")))
        (cli.cli-args-fail! (&mut args) "cache: expected a prune token"))
      (when
        args.failed
        (return (cache-query-error (& (str_cat.str-cat args.error "\n")))))
      (let
        [explicit : bool (not (string.eq (& selected) ""))]
        (match (load.compiler-load-select-manifest-path selected explicit)
          [(CompilerLoadNoPath)
            (cache-query-error
              "cache: could not find typelisp.pkg from '.' or any parent directory\n")]
          [(CompilerLoadSomePath selected-path)
            (let
              [path : String
                (build.build-package-normalize-manifest-path selected-path)]
              (unless
                (cache-regular-file? (& path))
                (return
                  (cache-query-error
                    "cache: package manifest is missing or is not a regular file\n")))
              (let
                [directory : String (load.compiler-load-dirname (& path))]
                [configured : String
                  (build.build-configured-package-cache-root (& directory))]
                [cwd : String (load.compiler-load-invocation-cwd)]
                [manifest : String
                  (cli.compiler-invocation-path (& path) (& cwd))]
                [root : String
                  (cli.compiler-invocation-path
                    (&
                      (build.build-effective-package-cache-root
                        (& directory)
                        (& configured)))
                    (& cwd))]
                (cache-root-report
                  (& root)
                  (& manifest)
                  (if (string.eq (& configured) "")
                    "default"
                    "configured"))
                (cond
                  [(string.eq (& command) "location") 0]
                  [(string.eq (& command) "prune")
                    (cache-prune
                      (& root)
                      (& (load.compiler-load-dirname (& manifest)))
                      apply)]
                  [(string.eq (& command) "restore")
                    (cache-prune-report
                      (& (prune.run (& root) (Restore token) prune.never-fails)))]
                  [(string.eq (& command) "purge")
                    (cache-prune-report
                      (& (prune.run (& root) (Purge token) prune.never-fails)))]
                  [else
                    (cache-inspect
                      (& root)
                      (& (load.compiler-load-dirname (& manifest)))
                      (string.eq (& command) "verify"))])))])))))