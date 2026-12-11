;; The configured cache root and its ancestors are caller-trusted. The cache
;; owns the staging namespace. Cooperating writers never mutate another
;; attempt and serialize every destination mutation through the same guard.
(import package_cache_core as cache)
(import stdlib.fs)
(import stdlib.fs_rooted as rooted)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.str_cat_runtime as str_cat)

(defenum Checkpoint
  (Root)
  (DestinationParent)
  (StagingParent)
  (Begin)
  (Populate)
  (Checkout)
  (ValidateCheckout)
  (ValidateInventory)
  (Metadata)
  (Marker)
  (ValidateStage)
  (LockSlot)
  (Rename)
  (ValidateWinner)
  (ReuseWinner)
  (Quarantine))

(define (never-cancelled [_phase : Checkpoint]) : bool
  false)

(define (cancel-message [phase : Checkpoint]) : String
  (str_cat.str-cat-scoped
    "cache transaction cancelled before "
    (match phase
      [(Root) "cache root"]
      [(DestinationParent) "destination parent"]
      [(StagingParent) "staging parent"]
      [(Begin) "stage claim"]
      [(Populate) "population"]
      [(Checkout) "checkout"]
      [(ValidateCheckout) "checkout validation"]
      [(ValidateInventory) "inventory validation"]
      [(Metadata) "metadata"]
      [(Marker) "completion marker"]
      [(ValidateStage) "stage validation"]
      [(LockSlot) "slot lock"]
      [(Rename) "publication rename"]
      [(ValidateWinner) "winner validation"]
      [(ReuseWinner) "winner reuse"]
      [(Quarantine) "quarantine"])))

(defenum StageState
  (Active)
  (Committed)
  (Finished))

(defenum StageLease
  (Held fs.FsFileLock)
  (Ended))

(defstruct Stage
  (:cleanup drop-stage)
  (directory rooted.Directory (:opaque) (:owned))
  (name String (:opaque))
  (path String (:opaque))
  (state StageState (:opaque))
  (lease StageLease (:opaque)))

(defenum ResultStage
  (:cleanup drop-result-stage)
  (:must-use)
  (Ok Stage (:owned))
  (Err String))

(defenum StageClaim
  (:cleanup drop-stage-claim)
  (:must-use)
  (Claimed Stage (:owned))
  (Taken)
  (Failed String))

(defenum Admission
  (:must-use)
  (Admitted cache.PackageVerifiedInventory)
  (Invalid String)
  (Unavailable String))

(defenum Publication
  (Published)
  (ReusedWinner))

(defstruct PublishedEntry
  (outcome Publication)
  (proof cache.PackageVerifiedInventory))

(defenum ResultPublication
  (:must-use)
  (Ok PublishedEntry)
  (Err String))

(define (outcome-text [status : rooted.Outcome]) : String
  (match status
    [(Ok) "ok"]
    [(InvalidComponent) "invalid component"]
    [(InvalidUtf8 _) "invalid UTF-8"]
    [(NameTooLong) "name too long"]
    [(NotFound) "not found"]
    [(AlreadyExists) "already exists"]
    [(UnsafeResolution) "unsafe resolution"]
    [(WrongKind) "wrong kind"]
    [(PermissionDenied) "permission denied"]
    [(Unsupported) "operation unsupported"]
    [(IoFailure) "I/O failure"]
    [(Cancelled) "cancelled"]
    [(LengthMismatch) "tree or data limit exceeded"]
    [(WriteFailure) "write failed"]
    [(ModeFailure) "mode change failed"]
    [(FlushFailure) "flush failed"]
    [(CloseFailure) "close failed"]
    [(Closed) "closed"]
    [(SharingViolation) "sharing violation"]
    [(ReadOnly) "read only"]))

;; An empty diagnostic denotes success. Report any close independently of
;; the operation that triggered it.
(define (status-error [action : (& str)] [status : rooted.Status]) : String
  (let
    [operation : String
      (if (rooted.ok? status.operation)
        ""
        (str_cat.str-cat-scoped
          (string.copy action)
          ": "
          (outcome-text status.operation)))]
    (match status.close
      [(or (Ok) (Closed)) operation]
      [_
        (join-errors
          (& operation)
          (&
            (str_cat.str-cat-scoped
              (string.copy action)
              " close: "
              (outcome-text status.close))))])))

(define (join-errors [first : (& str)] [second : (& str)]) : String
  (cond
    [(string.eq first "") (string.copy second)]
    [(string.eq second "") (string.copy first)]
    [else (string.concat3-borrowed first "; " second)]))

(define (mutation-error [action : (& str)] [result : rooted.Mutation]) : String
  (let
    [operation : String
      (status-error action (rooted.Status result.operation result.close))]
    (match result.flush
      [(or (Ok) (Closed)) operation]
      [_
        (join-errors
          (& operation)
          (&
            (str_cat.str-cat-scoped
              (string.copy action)
              " flush: "
              (outcome-text result.flush))))])))

(define (stage-component [attempt : i64]) : String
  (str_cat.str-cat-scoped
    "dep-"
    (string.int->string (fs.process-id))
    "-"
    (string.int->string attempt)))

;; A stage is live while its `<stage>.lease` file is locked. The lease is
;; taken before the directory exists, and the system releases it when its
;; process dies, so a lease that can be locked names an abandoned stage. A
;; stage without a lease is an older compiler's and is left alone. Leases are
;; created, swept and deleted only under the `_staging.lock` guard, so a name
;; never gets a second lease file while the first one is still locked.
(define (lock-staging [staging-path : (& str)]) : fs.ResultFsFileLock
  (fs.file-lock-acquire
    (& (str_cat.str-cat-scoped (string.copy staging-path) ".lock"))))

(define (release-error [action : (& str)] [lock : fs.FsFileLock]) : String
  (match (fs.file-lock-release lock)
    [(OkIoUnit) ""]
    [(ErrIoUnit error)
      (str_cat.str-cat-scoped
        (string.copy action)
        ": "
        (io.error-message error))]))

;; Caller holds the staging guard. Windows deletes a locked file only once it
;; is closed, so release first.
(define (drop-lease! [lease : fs.FsFileLock] [stage-path : (& str)]) : String
  (let
    [released : String (release-error "release cache stage lease" lease)]
    [removed : String
      (match (fs.try-remove-file-if-exists
        (& (cache.package-cache-lease-path stage-path)))
        [(OkIoUnit) ""]
        [(ErrIoUnit error)
          (str_cat.str-cat-scoped
            "remove cache stage lease: "
            (io.error-message error))])]
    (join-errors (& released) (& removed))))

;; Remove one abandoned stage, then its lease. A stage that cannot be removed
;; keeps its lease file, so a later fetch tries again.
(define (sweep-stage!
  [parent : (& rooted.Directory)]
  [name : (& str)]
  [path : (& str)]) : unit
  (match (fs.file-lock-try-acquire (& (cache.package-cache-lease-path path)))
    [(LockedFsFileTryLock lease)
      (let
        [gone : bool
          (match (fs.try-file-kind-no-follow path)
            [(ErrFsFileKind (IoNotFound _)) true]
            [(ErrFsFileKind _) false]
            [(OkFsFileKind _)
              (rooted.ok? (rooted.remove-entry-tree! parent name).operation)])]
        [_ : String
          (if gone
            (drop-lease! lease path)
            (release-error "release cache stage lease" lease))]
        unit)]
    [_ unit]))

;; Caller holds the staging guard. Cleanup is best effort: no failure here
;; stops the fetch that found the leftovers.
(define (sweep-stages! [parent : (& rooted.Directory)] [parent-path : (& str)]) : unit
  (match (fs.try-read-dir parent-path)
    [(ErrIoStringVector _) unit]
    [(OkIoStringVector entries)
      (for [i (iterator.range 0 (fs.string-vector-len (& entries)))]
        (let
          [entry : String (fs.string-vector-get (& entries) i "")]
          [stem : i64 (- (string.string-length (& entry)) 6)]
          (when
            (and
              (> stem 4)
              (string.is-string-prefix-at (& entry) "dep-" 0)
              (string.is-string-prefix-at (& entry) ".lease" stem))
            (let
              [name : String (string.substring (& entry) 0 stem)]
              [path : String (fs.path-join parent-path (& name))]
              [problem : String
                (cache.package-cache-guard-path-error
                  (& (cache.package-cache-lease-path (& path))))]
              (when
                (string.eq (& problem) "")
                (sweep-stage! parent (& name) (& path)))))))]))

;; Create the leased directory `name`. Any outcome but `Claimed` gives the
;; lease up again.
(define (claim-stage
  [parent : (& rooted.Directory)]
  [name : String]
  [path : String]
  [lease : fs.FsFileLock]) : StageClaim
  (let
    ;; Defer cancellation between exclusive creation and handle acquisition.
    ;; Linux mkdirat can succeed before a handle is available.
    [rollback : rooted.Outcome rooted.Closed]
    [dir : rooted.Directory
      (rooted.create-population-directory
        parent
        (& name)
        (&mut rollback)
        rooted.never-cancelled)]
    [status : rooted.Status (rooted.directory-status (& dir))]
    (when
      (rooted.ok? status.operation)
      (return (Claimed (Stage dir name path Active (Held lease)))))
    (rooted.drop-directory dir)
    (let
      [unleased : String (drop-lease! lease (& path))]
      [rolled-back : String
        (match rollback
          [(Closed) ""]
          [_
            (status-error
              "roll back cache stage claim"
              (rooted.Status rollback rooted.Closed))])]
      [taken : bool
        (match status.operation
          [(AlreadyExists)
            (match status.close
              [(or (Ok) (Closed)) true]
              [_ false])]
          [_ false])]
      [cleanup : String (join-errors (& rolled-back) (& unleased))]
      (if (and taken (string.eq (& cleanup) ""))
        (Taken)
        (Failed
          (join-errors
            (& (status-error "claim cache stage" status))
            (& cleanup)))))))

(define (begin-attempt
  [parent : (& rooted.Directory)]
  [parent-path : (& str)]
  [cancel : (-> Checkpoint bool)]) : ResultStage
  (for [attempt (iterator.range 1 65)]
    (when (cancel Begin) (return (Err (cancel-message Begin))))
    (let
      [name : String (stage-component attempt)]
      [path : String (fs.path-join parent-path (& name))]
      [lease-path : String (cache.package-cache-lease-path (& path))]
      [problem : String (cache.package-cache-guard-path-error (& lease-path))]
      (unless
        (string.eq (& problem) "")
        (return (Err (str_cat.str-cat-scoped "lease cache stage: " problem))))
      (match (fs.file-lock-try-acquire (& lease-path))
        ;; Another live stage of this name: this process's own or, where
        ;; several systems share the cache, one of a process with its ID.
        [(BusyFsFileTryLock) unit]
        [(ErrFsFileTryLock error)
          (return
            (Err
              (str_cat.str-cat-scoped
                "lease cache stage: "
                (io.error-message error))))]
        [(LockedFsFileTryLock lease)
          (match (claim-stage parent name path lease)
            [(Claimed stage) (return (Ok stage))]
            [(Taken) unit]
            [(Failed reason) (return (Err reason))])])))
  (Err "cache stage collision limit reached"))

;; Remove abandoned stages, then claim a fresh one.
(define (begin
  [parent : (& rooted.Directory)]
  [parent-path : (& str)]
  [cancel : (-> Checkpoint bool)]) : ResultStage
  (when (cancel Begin) (return (Err (cancel-message Begin))))
  (match (lock-staging parent-path)
    [(ErrFsFileLock error)
      (Err
        (str_cat.str-cat-scoped "lock cache stages: " (io.error-message error)))]
    [(OkFsFileLock guard)
      (sweep-stages! parent parent-path)
      (let
        [claimed : ResultStage (begin-attempt parent parent-path cancel)]
        ;; The lock ends with its handle even when the release reports an
        ;; error, so the claimed stage stays valid.
        [_ : String (release-error "unlock cache stages" guard)]
        claimed)]))

(define (open-parent [root : (& rooted.Directory)] [name : (& str)]) : rooted.Directory
  (let
    [dir : rooted.Directory
      (rooted.create-directory root name rooted.never-cancelled)]
    (match (rooted.directory-status (& dir)).operation
      [(AlreadyExists)
        (rooted.drop-directory dir)
        (rooted.reopen-directory root name)]
      [_ dir])))

(define (stage-path [stage : (& stage Stage)]) : (& stage str)
  (& stage.path))

;; The stage's own directory, for the population that writes into it.
(define (stage-directory [stage : (& stage Stage)]) : (& stage rooted.Directory)
  (& stage.directory))

;; End the lease of a stage. After a failed removal the lease file stays, so a
;; later fetch removes the stage.
(define (finish-lease! [stage : (&mut Stage)] [gone : bool]) : String
  (match (replace! stage.lease (Ended))
    [(Ended) ""]
    [(Held lease)
      (unless gone (return (release-error "release cache stage lease" lease)))
      (match (lock-staging (& (fs.dirname (& stage.path))))
        [(OkFsFileLock guard)
          (let
            [dropped : String (drop-lease! lease (& stage.path))]
            (join-errors
              (& dropped)
              (& (release-error "unlock cache stages" guard))))]
        [(ErrFsFileLock error)
          (str_cat.str-cat-scoped
            "lock cache stages: "
            (io.error-message error))])]))

(define (finish! [stage : (&mut Stage)] [parent : (& rooted.Directory)]) : String
  (let
    [cleanup : String
      (match stage.state
        [(Active)
          (status-error
            "cache stage cleanup"
            (rooted.remove-owned-tree!
              parent
              (& stage.name)
              (&mut stage.directory)))]
        [(Committed) ""]
        [(Finished) (return "")])]
    (set! stage.state Finished)
    (let
      [closed : String
        (join-errors
          (& cleanup)
          (&
            (status-error
              "cache stage"
              (rooted.Status
                rooted.Ok
                (rooted.close-directory! (&mut stage.directory))))))]
      [unleased : String (finish-lease! stage (string.eq (& cleanup) ""))]
      (join-errors (& closed) (& unleased)))))

(define (quarantine
  [parent : (& rooted.Directory)]
  [component : (& str)]
  [cancel : (-> Checkpoint bool)]) : String
  (for [attempt (iterator.range 1 65)]
    (when (cancel Quarantine) (return (cancel-message Quarantine)))
    (let
      [backup : String
        (str_cat.str-cat-scoped
          (string.copy component)
          ".corrupt."
          (string.int->string attempt))]
      [result : rooted.Mutation
        (rooted.quarantine-entry parent component (& backup))]
      (match result.operation
        [(AlreadyExists)
          (match result.close
            [(or (Ok) (Closed)) unit]
            [_
              (return (mutation-error "quarantine invalid cache winner" result))])]
        [_ (return (mutation-error "quarantine invalid cache winner" result))])))
  "cache quarantine collision limit reached")

(defenum PublishAttempt
  (:must-use)
  (Occupied)
  (Done ResultPublication))

;; Admit the current stage under the slot lock on each rename attempt.
;; The caller owns the stage exclusively through the rooted rename.
(define (try-publish!
  [stage : (&mut Stage)]
  [staging : (& rooted.Directory)]
  [destination : (& rooted.Directory)]
  [component : (& str)]
  [key : (& identity cache.PackageCacheKey)]
  [cancel : (-> Checkpoint bool)]
  [admit : (-> (& candidate str) (& identity cache.PackageCacheKey) Admission)]) : PublishAttempt
  (when
    (cancel ValidateStage)
    (return (Done (Err (cancel-message ValidateStage)))))
  (let
    [proof : cache.PackageVerifiedInventory
      (match (admit (& stage.path) key)
        [(Admitted proof) proof]
        [(or (Invalid reason) (Unavailable reason))
          (return
            (Done
              (Err (str_cat.str-cat-scoped "validate cache stage: " reason))))])]
    [result : rooted.Mutation
      (rooted.publish-directory!
        staging
        (& stage.name)
        (&mut stage.directory)
        destination
        component
        ;; Rename is a read-only cancellation poll after the inventory walk.
        (lambda () : bool
          (cancel Rename)))]
    (when (rooted.ok? result.operation) (set! stage.state Committed))
    (match result.operation
      [(AlreadyExists)
        (let
          [failure : String
            (mutation-error
              "cache publish race"
              (rooted.Mutation rooted.Ok result.flush result.close))]
          (if (string.eq (& failure) "")
            Occupied
            (Done (Err failure))))]
      [_
        (let
          [failure : String (mutation-error "publish cache stage" result)]
          (Done
            (if (string.eq (& failure) "")
              (Ok (PublishedEntry Published proof))
              (Err failure))))])))

(define (resolve-winner!
  [stage : (&mut Stage)]
  [staging : (& rooted.Directory)]
  [destination : (& rooted.Directory)]
  [component : (& str)]
  [admission : cache.PackageCacheEntryState]
  [key : (& identity cache.PackageCacheKey)]
  [cancel : (-> Checkpoint bool)]
  [admit : (-> (& candidate str) (& identity cache.PackageCacheKey) Admission)]) : ResultPublication
  (match admission
    [(Miss _) (Err "cache publish race: winner disappeared")]
    [(CompleteHit proof)
      (if (cancel ReuseWinner)
        (Err (cancel-message ReuseWinner))
        (Ok (PublishedEntry ReusedWinner proof)))]
    [(Unavailable reason)
      (Err
        (str_cat.str-cat-scoped
          "cache publish race: could not validate winner: "
          reason))]
    [(PartialOrCorrupt path reason)
      ;; A live lease means another process may still be reading the entry,
      ;; so it is never moved from under that reader.
      (let
        [lease : fs.FsFileLock
          (match (fs.file-lock-try-acquire
            (& (cache.package-cache-lease-path (& path))))
            [(LockedFsFileTryLock lock) lock]
            [(BusyFsFileTryLock)
              (return
                (Err
                  (str_cat.str-cat-scoped
                    "cache entry is corrupt and in use by another process: "
                    reason)))]
            [(ErrFsFileTryLock error)
              (return
                (Err
                  (str_cat.str-cat-scoped
                    "lease cache entry: "
                    (io.error-message error))))])]
        [moved : String (quarantine destination component cancel)]
        [quarantined : String
          (match (fs.file-lock-release lease)
            [(OkIoUnit) moved]
            [(ErrIoUnit error)
              (join-errors
                (& moved)
                (&
                  (str_cat.str-cat-scoped
                    "release cache lease: "
                    (io.error-message error))))])]
        (unless
          (string.eq (& quarantined) "")
          (return
            (Err
              (join-errors
                (& (str_cat.str-cat-scoped "invalid cache winner: " reason))
                (& quarantined)))))
        (match (try-publish!
          stage
          staging
          destination
          component
          key
          cancel
          admit)
          [(Done result) result]
          [(Occupied) (Err "publish repaired cache entry: already exists")]))]))

(define (observe
  [destination : (& rooted.Directory)]
  [component : (& str)]
  [path : (& str)]
  [key : (& identity cache.PackageCacheKey)]
  [validate
    : (-> (& candidate str) (& identity cache.PackageCacheKey) Admission)]) : cache.PackageCacheEntryState
  (with
    ([observed
        (rooted.reopen-directory destination component)
        rooted.drop-directory])
    (let
      [status : rooted.Status (rooted.directory-status (& observed))]
      (match status.close
        [(or (Ok) (Closed)) unit]
        [_ (return (Unavailable (status-error "open cache winner" status)))])
      (match status.operation
        [(Ok)
          (let
            [admission : Admission (validate path key)]
            [closed : rooted.Outcome (rooted.close-directory! (&mut observed))]
            (if (rooted.ok? closed)
              (match admission
                [(Admitted proof) (CompleteHit proof)]
                [(Invalid reason) (PartialOrCorrupt (string.copy path) reason)]
                [(Unavailable reason) (Unavailable reason)])
              (let
                [failure : String
                  (status-error "cache winner" (rooted.Status rooted.Ok closed))]
                (match admission
                  [(Admitted _) (Unavailable failure)]
                  [(or (Invalid reason) (Unavailable reason))
                    (Unavailable (join-errors (& reason) (& failure)))]))))]
        [(or (WrongKind) (UnsafeResolution))
          ;; A link or file is corrupt, but a directory rejected by the
          ;; rooted opener (for example a mount) must remain untouched.
          (match (fs.try-file-kind-no-follow path)
            [(OkFsFileKind kind)
              (if (fs.file-kind-directory? kind)
                (Unavailable (status-error "open cache winner" status))
                (PartialOrCorrupt
                  (string.copy path)
                  "checkout inventory: cache root is not a physical directory"))]
            [_ (Unavailable (status-error "open cache winner" status))])]
        [(NotFound) (Miss (string.copy path))]
        [_ (Unavailable (status-error "open cache winner" status))]))))

;; Caller holds the slot lock. Pin first: a prune that already moved the
;; entry leaves a clean miss. Only a complete hit keeps its pin for the rest
;; of the process, so a transient look never blocks a repair. An entry this
;; process already pinned reuses that lease.
(define (lookup-held
  [destination : (& rooted.Directory)]
  [component : (& str)]
  [path : (& str)]
  [key : (& identity cache.PackageCacheKey)]
  [validate
    : (-> (& candidate str) (& identity cache.PackageCacheKey) Admission)]) : cache.PackageCacheEntryState
  (when
    (cache.package-cache-entry-pinned? path)
    (return (observe destination component path key validate)))
  (let
    [lease-path : String (cache.package-cache-lease-path path)]
    [problem : String (cache.package-cache-guard-path-error (& lease-path))]
    (unless
      (string.eq (& problem) "")
      (return
        (Unavailable (str_cat.str-cat-scoped "pin cache entry: " problem))))
    (let
      [lease : fs.FsFileLock
        (match (fs.file-lock-acquire-shared (& lease-path))
          [(OkFsFileLock lock) lock]
          [(ErrFsFileLock error)
            (return
              (Unavailable
                (str_cat.str-cat-scoped
                  "pin cache entry: "
                  (io.error-message error))))])]
      [state : cache.PackageCacheEntryState
        (observe destination component path key validate)]
      [hit : bool
        (match (& state)
          [(CompleteHit _) true]
          [_ false])]
      (if hit
        (let
          ;; Dropping the handle keeps the lease until the process exits.
          [_ (cache.package-cache-entry-pinned! path)]
          state)
        (match (fs.file-lock-release lease)
          [(OkIoUnit) state]
          [(ErrIoUnit error)
            (Unavailable
              (str_cat.str-cat-scoped
                "unpin cache entry: "
                (io.error-message error)))])))))

(define (lookup
  [destination : (& rooted.Directory)]
  [component : (& str)]
  [path : (& str)]
  [key : (& identity cache.PackageCacheKey)]
  [validate
    : (-> (& candidate str) (& identity cache.PackageCacheKey) Admission)]) : cache.PackageCacheEntryState
  (let
    [guard : String (str_cat.str-cat-scoped (string.copy path) ".lock")]
    [guard-error : String (cache.package-cache-guard-path-error (& guard))]
    (unless
      (string.eq (& guard-error) "")
      (return
        (Unavailable (str_cat.str-cat-scoped "lock cache entry: " guard-error))))
    (let
      [lock : fs.FsFileLock
        (match (fs.file-lock-acquire (& guard))
          [(OkFsFileLock lock) lock]
          [(ErrFsFileLock error)
            (return
              (Unavailable
                (str_cat.str-cat-scoped
                  "lock cache entry: "
                  (io.error-message error))))])]
      [state : cache.PackageCacheEntryState
        (lookup-held destination component path key validate)]
      (match (fs.file-lock-release lock)
        [(OkIoUnit) state]
        [(ErrIoUnit error)
          (Unavailable
            (str_cat.str-cat-scoped
              "unlock cache entry: "
              (io.error-message error)))]))))

(define (slot-component? [component : (& str)]) : bool
  (let
    [length : i64 (string.string-length component)]
    (unless (and (> length 0) (<= length 64)) (return false))
    (for [i (iterator.range 0 length)]
      (let
        [letter : char (string.char-at component i)]
        (unless
          (or
            (and (>= letter 'a') (<= letter 'z'))
            (and (>= letter '0') (<= letter '9'))
            (= letter '-'))
          (return false))))
    true))

;; The caller populated the stage and wrote completion data. The same
;; admission check must pass for the stage and for a concurrent winner.
(define (publish!
  [stage : (&mut Stage)]
  [staging : (& rooted.Directory)]
  [destination : (& rooted.Directory)]
  [destination-path : (& str)]
  [component : (& str)]
  [key : (& identity cache.PackageCacheKey)]
  [cancel : (-> Checkpoint bool)]
  [admit : (-> (& candidate str) (& identity cache.PackageCacheKey) Admission)]) : ResultPublication
  (match stage.state
    [(Active) unit]
    [_ (return (Err "cache stage is no longer active"))])
  (unless
    (slot-component? component)
    (return (Err "invalid package cache slot")))
  (let
    [entry : String (fs.path-join destination-path component)]
    [guard : String (str_cat.str-cat-scoped (string.copy (& entry)) ".lock")]
    [guard-error : String (cache.package-cache-guard-path-error (& guard))]
    (when (cancel LockSlot) (return (Err (cancel-message LockSlot))))
    (unless
      (string.eq (& guard-error) "")
      (return (Err (str_cat.str-cat-scoped "lock cache entry: " guard-error))))
    (let
      [lock : fs.FsFileLock
        (match (fs.file-lock-acquire (& guard))
          [(OkFsFileLock lock) lock]
          [(ErrFsFileLock error)
            (return
              (Err
                (str_cat.str-cat-scoped
                  "lock cache entry: "
                  (io.error-message error))))])]
      [published : ResultPublication
        (match (try-publish!
          stage
          staging
          destination
          component
          key
          cancel
          admit)
          [(Done result) result]
          [(Occupied)
            (resolve-winner!
              stage
              staging
              destination
              component
              (if (cancel ValidateWinner)
                (Unavailable (cancel-message ValidateWinner))
                (lookup-held destination component (& entry) key admit))
              key
              cancel
              admit)])]
      ;; Pin before the slot lock is released so prune cannot move the
      ;; published or reused winner from under this process.
      [result : ResultPublication
        (match published
          [(Ok publication)
            (let
              [pinned : String (cache.package-cache-pin-entry! (& entry))]
              (if (string.eq (& pinned) "")
                (Ok publication)
                (Err pinned)))]
          [(Err reason) (Err reason)])]
      (match (fs.file-lock-release lock)
        [(OkIoUnit) result]
        [(ErrIoUnit error)
          (let
            [close : String
              (str_cat.str-cat-scoped
                "unlock cache entry: "
                (io.error-message error))]
            (match result
              [(Err reason) (Err (join-errors (& reason) (& close)))]
              [(Ok _) (Err close)]))]))))