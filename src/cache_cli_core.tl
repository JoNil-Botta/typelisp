;; Read-only queries of the selected package's versioned remote cache.
(import build_cli_core as build)
(import cli_event_core as events)
(import cli_option_core as cli)
(import compiler_load as load)
(import package_cache_core as cache)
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
  "--manifest-path <path>")

(define (cache-command? [name : (& str)]) : bool
  (or (string.eq name "location") (string.eq name "status")))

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

(define (cache-public-component? [component : (& str)]) : bool
  (let
    [prefix : String
      (cache.package-cache-escape-component "https://github.com/")]
    [start : i64 (string.string-length (& prefix))]
    [end : i64 (string.string-length component)]
    (unless (string.is-string-prefix-at component (& prefix) 0) (return false))
    (for [index (iterator.range start end)]
      (unless
        (cache.package-cache-safe-code?
          (cast (string.string-ref component index) : i64))
        (return false)))
    (events.public-github-cache-component? component start end)))

(define (cache-display-slot [component : (& str)] [commit : (& str)]) : String
  (str_cat.str-cat
    "git/"
    (if (cache-public-component? component)
      (string.copy component)
      "<redacted-remote>")
    "/rev/"
    (string.copy commit)))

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
      (if (cache-public-component?
        (& (cache.package-cache-escape-component (& entry.url))))
        (string.copy (& entry.url))
        "<redacted-remote>")]
    [remote-id : String
      (if orphan
        ""
        (cache-id (& entry.url)))]
    [pin : String (cache-public-pin (& entry.pin-value))]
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
        (events.string-field (&mut out) "integrity" "unverified")
        (events.nullable-string-field
          (&mut out)
          "detail"
          (& observation.detail))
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
          "{} (slot {}) {} [integrity unverified, size {}]\n"
          (cache-quoted slot)
          (string.copy slot-id)
          (string.copy (& observation.state))
          (if (< observation.size-bytes 0)
            "unavailable"
            (str_cat.str-cat
              (string.int->string observation.size-bytes)
              " bytes")))
        (unless
          (string.eq (& observation.detail) "")
          (io.print-format "  {}\n" (string.copy (& observation.detail))))))))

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
    (match (cache.package-cache-read-entry path (& metadata) (& marker) key)
      [(CompleteHit _)
        (if (cache-regular-file?
          (& (build.build-package-cache-manifest-path path)))
          (CacheObservation "metadata-complete" "" size)
          (CacheObservation "corrupt" "missing or invalid cached manifest" size))]
      [(MetadataReadFailure _)
        (CacheObservation "unavailable" "could not read metadata" size)]
      [(MarkerReadFailure _)
        (CacheObservation "unavailable" "could not read completion marker" size)]
      [(PartialOrCorrupt _ _)
        (CacheObservation "corrupt" "invalid cache metadata or marker" size)]
      [(Miss _)
        (CacheObservation "unavailable" "entry changed during observation" size)])))

(define (cache-observe-entry
  [path : (& str)]
  [key : (& cache.PackageCacheKey)]
  [orphan : bool]) : CacheObservation
  (match (fs.try-file-kind-no-follow path)
    [(OkFsFileKind (FsFileDirectory))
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

(define (cache-observe-reference
  [root : (& str)]
  [git : (& str)]
  [component : (& str)]
  [entry : (& lock.PackageLockEntry)]) : CacheObservation
  (let
    [key : cache.PackageCacheKey
      (cache.PackageCacheKey
        (string.copy (& entry.url))
        (string.copy (& entry.commit)))]
    [remote : String (fs.path-join git component)]
    [rev : String (fs.path-join (& remote) "rev")]
    (match (cache-directory git)
      [(Missing) (CacheObservation "missing" "" -1)]
      [(Unavailable)
        (CacheObservation "unavailable" "cannot access cache Git directory" -1)]
      [(Present)
        (match (cache-directory (& remote))
          [(Missing) (CacheObservation "missing" "" -1)]
          [(Unavailable)
            (CacheObservation "unavailable" "cannot access remote directory" -1)]
          [(Present)
            (match (cache-directory (& rev))
              [(Missing) (CacheObservation "missing" "" -1)]
              [(Unavailable)
                (CacheObservation
                  "unavailable"
                  "cannot access revision directory"
                  -1)]
              [(Present)
                (cache-observe-entry
                  (& (cache.package-cache-entry-path root (& key)))
                  (& key)
                  false)])])])))

(define (cache-report-references
  [root-state : CacheDirectory]
  [root : (& str)]
  [git : (& str)]
  [entries : (& refs lock_entries.Vec)]
  [referenced : (&mut names.Vec)]) : bool
  (let
    [ok : bool true]
    [view : (& refs (Slice lock.PackageLockEntry)) (lock_entries.view entries)]
    (for [index (iterator.range 0 (array-length view))]
      (let
        [entry : (& refs lock.PackageLockEntry) (& (array-ref view index))]
        [component : String
          (cache.package-cache-escape-component (& entry.url))]
        [slot-id : String (cache-id (& component))]
        [slot : String (cache-display-slot (& component) (& entry.commit))]
        [observation : CacheObservation
          (match root-state
            [(Unavailable)
              (CacheObservation "unavailable" "cannot access cache root" -1)]
            [_ (cache-observe-reference root git (& component) entry)])]
        (names.push-ref!
          referenced
          (str_cat.str-cat
            (string.copy (& slot-id))
            (string.copy (& entry.commit))))
        (cache-observation-report
          (& observation)
          (& slot)
          (& slot-id)
          entry
          false)
        (when (string.eq (& observation.state) "unavailable") (set! ok false))))
    ok))

(define (cache-quarantined? [name : (& str)]) : bool
  (let
    [offset : i64 (string.index-of-byte name 0 (cast '.' : u8))]
    [suffix : i64 (+ offset 9)]
    [length : i64 (string.string-length name)]
    (unless
      (and
        (> offset 0)
        (< suffix length)
        (string.is-string-prefix-at name ".corrupt." offset)
        (cache.package-cache-canonical-commit?
          (string.substring-view name 0 offset)))
      (return false))
    (for [index (iterator.range suffix length)]
      (let
        [digit : char (string.string-ref name index)]
        (unless (and (>= digit '0') (<= digit '9')) (return false))))
    true))

(define (cache-report-orphans-in-remote
  [git : (& str)]
  [component : (& str)]
  [referenced : (& names.Vec)]) : bool
  (let
    [slot-id : String (cache-id component)]
    [remote : String (fs.path-join git component)]
    (match (cache-directory (& remote))
      [(Present) unit]
      [_
        (return
          (cache-inventory-error (& slot-id) "cannot access remote directory"))])
    (let
      [rev : String (fs.path-join (& remote) "rev")]
      (match (cache-directory (& rev))
        [(Missing) true]
        [(Unavailable)
          (cache-inventory-error (& slot-id) "cannot access revision directory")]
        [(Present)
          (match (fs.try-read-dir (& rev))
            [(ErrIoStringVector _)
              (cache-inventory-error
                (& slot-id)
                "cannot list revision directory")]
            [(OkIoStringVector entries)
              (let
                [sorted : fs.FsStringVector entries]
                [ok : bool true]
                (name_sort.sort! (&mut sorted.items) sort.string-less?)
                (for [commit (& sorted.items)]
                  (cond
                    [(cache-quarantined? commit) unit]
                    [(not (cache.package-cache-canonical-commit? commit))
                      (set!
                        ok
                        (cache-inventory-error
                          (& slot-id)
                          "invalid revision entry name"))]
                    [(not
                        (names.contains?
                          referenced
                          (&
                            (str_cat.str-cat
                              (string.copy (& slot-id))
                              (string.copy commit)))))
                      (let
                        [entry : lock.PackageLockEntry
                          (lock.PackageLockEntry
                            ""
                            ""
                            (Rev)
                            ""
                            (string.copy commit))]
                        [key : cache.PackageCacheKey
                          (cache.PackageCacheKey "" "")]
                        [observation : CacheObservation
                          (cache-observe-entry
                            (& (fs.path-join (& rev) commit))
                            (& key)
                            true)]
                        (cache-observation-report
                          (& observation)
                          (& (cache-display-slot component commit))
                          (& slot-id)
                          (& entry)
                          true)
                        (when
                          (string.eq (& observation.state) "unavailable")
                          (set! ok false)))]
                    [else unit]))
                ok)])]))))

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
              (unless
                (if (cache-child-name? name true)
                  (cache-report-orphans-in-remote git name referenced)
                  (cache-inventory-error "git" "invalid remote directory name"))
                (set! ok false)))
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

(define (cache-status [root : (& str)] [directory : (& str)]) : i64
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
    (match (lock.package-lock-transaction-read (string.copy (& path)))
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
          root
          (& git)
          (& entries)
          (&mut referenced))]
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

(define (cache-run-from [start : i64] [count : i64]) : i64
  (let
    [command : String
      (if (< start count)
        (cli.cli-argv start)
        "")]
    (unless
      (cache-command? (& command))
      (return (cache-query-error "cache: expected 'location' or 'status'\n")))
    (let
      [args : cli.CliArgs
        (cli.cli-args "cache" (cache-cli-options) (+ start 1) count)]
      [selected : String ""]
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
          [(cli.cli-flag? (& args.arg))
            (cli.cli-args-fail! (&mut args) "cache: unknown option")]
          [else
            (cli.cli-args-fail!
              (&mut args)
              "cache: unexpected positional argument")]))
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
                (if (string.eq (& command) "status")
                  (cache-status
                    (& root)
                    (& (load.compiler-load-dirname (& manifest))))
                  0)))])))))