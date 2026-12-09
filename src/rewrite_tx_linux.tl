;; rewrite_tx_linux.tl - Rooted effects for rewrite_tx_core on Linux.
;;
;; Every descendant step goes through retained rooted directories
;; (stdlib.fs_rooted_linux); a session names each directory by its
;; root-relative path.
(import rewrite_tx_core as core)
(import stdlib.byte_buf)
(import stdlib.crypto_random as random)
(import stdlib.fs_rooted_linux as lx)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.time)
(import stdlib.vector)
(import (vector.vector core.Candidate core) as candidate_vec)
(import (vector.vector core.Dest) as dest_vec)
(import (vector.vector core.Entry core) as entry_vec)
(import (vector.vector String) as string_vec)
(import (vector.vector lx.FsLinuxRootedDirectory core) as directory_vec)
(import (vector.vector lx.FsLinuxRootedGuard core) as guard_vec)
(import (vector.vector lx.FsLinuxRootedSourceSnapshot core) as snapshot_vec)

(defstruct Session
  (:cleanup cleanup-session)
  (fault (-> i64 i64 core.Fault))
  (cancel (-> bool))
  (deadline-ms i64)
  (paths string_vec.Vec)
  (dirs directory_vec.Vec (:owned))
  (guard-paths string_vec.Vec)
  (guards guard_vec.Vec (:owned)))

;; Return a refusal from an Outcome-returning entry point.
(defmacro (settle [step : Expr]) : Expr
  `(match ,step
    [(Err outcome) (return outcome)]
    [(Ok) unit]))

(define (ok? [result : lx.FsLinuxRootedResult]) : bool
  (lx.linux-rooted-result-ok? result))

(define (result-name [result : lx.FsLinuxRootedResult]) : String
  (match result
    [(LinuxRootedNotFound) "not found"]
    [(LinuxRootedUnsafeResolution) "unsafe resolution"]
    [(LinuxRootedWrongKind) "not a regular file"]
    [(LinuxRootedPermissionDenied) "permission denied"]
    [(LinuxRootedLockConflict) "locked by another writer"]
    [(LinuxRootedCancelled) "cancelled"]
    [(LinuxRootedUnsupported) "unsupported metadata"]
    [(LinuxRootedInvalidPermissions) "unsupported permissions"]
    [(LinuxRootedSourceChanged) "verification failed"]
    [_ "i/o failure"]))

(define (failure [path : (& str)] [result : lx.FsLinuxRootedResult]) : String
  (str_cat.str-cat path ": " (result-name result)))

;; Open the directory named by `path` from `start` below `parent`.
(define (walk
  [parent : (& lx.FsLinuxRootedDirectory)]
  [path : (& str)]
  [start : i64]) : lx.FsLinuxRootedDirectory
  (let
    [slash : i64 (string.index-of-byte path start (cast '/' : u8))]
    [end : i64
      (if (< slash 0)
        (string.string-length path)
        slash)]
    [next : lx.FsLinuxRootedDirectory
      (lx.linux-rooted-reopen-directory
        parent
        (string.substring-view path start (- end start))
        core.never-cancelled)]
    (if (or (< slash 0) (not (ok? (lx.linux-rooted-directory-result (& next)))))
      next
      (with
        ([held next lx.cleanup-linux-rooted-directory])
        (walk (& held) path (+ end 1))))))

;; The session's open directory for root-relative `path`.
(define (s-dir [session : (& session-l Session)] [path : (& str)]) : (&
    session-l
    lx.FsLinuxRootedDirectory)
  (let
    [dirs (directory_vec.view (& session.dirs))]
    (& (array-ref dirs (core.dir-index (& session.paths) path)))))

;; Open `path` below `root` once per session; with `guard`, also lock it.
(define (open-dir!
  [session : (&mut session-l Session)]
  [root : (& str)]
  [path : (& str)]
  [guard : bool]) : core.Step
  (when (>= (core.dir-index (& session.paths) path) 0) (return (Ok)))
  (let
    [dir : lx.FsLinuxRootedDirectory
      (if (= (string.string-length path) 0)
        (lx.linux-rooted-open-root root session.cancel)
        (with
          ([top
              (lx.linux-rooted-open-root root session.cancel)
              lx.cleanup-linux-rooted-directory])
          (if (ok? (lx.linux-rooted-directory-result (& top)))
            (walk (& top) path 0)
            (lx.linux-rooted-failed-directory
              (lx.linux-rooted-directory-result (& top))))))]
    [result : lx.FsLinuxRootedResult (lx.linux-rooted-directory-result (& dir))]
    (string_vec.push-ref! (&mut session.paths) (string.copy path))
    (directory_vec.push-ref! (&mut session.dirs) dir)
    (cond
      [(not (ok? result))
        (Err (Invalid (failure (& (core.shown path)) result)))]
      [guard (acquire session path)]
      [else (Ok)])))

;; Release a guard's lock now. Its close releases the lock even when the
;; unlock fails, so neither outcome changes what follows.
(define (unlock! [guard : (&mut lx.FsLinuxRootedGuard)]) : unit
  (let
    [_release : lx.FsLinuxRootedGuardRelease
      (lx.linux-rooted-guard-release! guard)]
    unit))

;; One nonblocking attempt per slice until the absolute monotonic deadline.
;; Holders unlink the guard before they release it, so a lock taken on a file
;; that no longer has the guard's name serializes nothing: drop it and retry.
(define (acquire [session : (&mut session-l Session)] [path : (& str)]) : core.Step
  (while true
    (let
      [guard : lx.FsLinuxRootedGuard
        (lx.linux-rooted-guard-acquire
          (s-dir session path)
          (& core.guard-name)
          session.cancel)]
      [locked : bool (ok? (lx.linux-rooted-guard-result (& guard)))]
      [result : lx.FsLinuxRootedResult
        (if locked
          (lx.linux-rooted-finish-operation
            (lx.linux-rooted-guard-revalidate
              (s-dir session path)
              (& core.guard-name)
              (& guard)
              session.cancel))
          (lx.linux-rooted-guard-result (& guard)))]
      [now : i64
        (match (time.monotonic-ms)
          [(OkTimeMs ms) ms]
          [(ErrTimeMs _) session.deadline-ms])]
      ;; A lock that does not serialize is released now, not at cleanup.
      (unless (ok? result) (unlock! (&mut guard)))
      (guard_vec.push-ref! (&mut session.guards) guard)
      (when
        (ok? result)
        (string_vec.push-ref! (&mut session.guard-paths) (string.copy path))
        (return (Ok)))
      (let
        [stale : bool
          (and
            locked
            (match result
              [(LinuxRootedNotFound) true]
              [(LinuxRootedIdentityChanged) true]
              [_ false]))]
        [busy : bool
          (match result
            [(LinuxRootedLockConflict) true]
            [_ false])]
        (unless
          (and
            (or stale busy)
            (< now session.deadline-ms)
            (not (session.cancel)))
          (return
            (Err
              (cond
                [(or stale busy)
                  (Conflict (failure (& (core.shown path)) result))]
                [else
                  (match result
                    [(LinuxRootedCancelled)
                      (Conflict (failure (& (core.shown path)) result))]
                    [_ (Invalid (failure (& (core.shown path)) result))])])))))
      (match result
        [(LinuxRootedLockConflict)
          (match (time.sleep-ms (core.min 10 (- session.deadline-ms now)))
            [(OkTimeUnit) unit]
            [(ErrTimeUnit _) unit])]
        [_ unit])))
  (Ok))

;; Unlink every guard while all are still held, then release them, so no
;; guard file outlives its session. A failed unlink leaves a guard file that
;; the next holder reuses and removes.
(define (release! [session : (&mut session-l Session)]) : unit
  (let
    [paths (string_vec.view (& session.guard-paths))]
    (for [i (iterator.range 0 (length paths))]
      (s-unlink session (& (array-ref paths i)) (& core.guard-name))))
  (let
    [guards (guard_vec.view-mut (&mut session.guards))]
    (for [i (iterator.range 0 (length guards))]
      (unlock! (&mut (array-ref guards i))))))

;; Read one regular entry with a byte bound; symlinks and specials fail.
(defenum Read
  (Found String)
  (Missing)
  (Failed lx.FsLinuxRootedResult))

(define (read-entry
  [dir : (& lx.FsLinuxRootedDirectory)]
  [name : (& str)]
  [limit : i64]) : Read
  (with
    ([file
        (lx.linux-rooted-reopen-file dir name core.never-cancelled)
        lx.cleanup-linux-rooted-read-file])
    (let
      [result : lx.FsLinuxRootedResult
        (lx.linux-rooted-read-file-result (& file))]
      [buf : byte_buf.ByteBuf (byte_buf.new)]
      (match result
        [(LinuxRootedOk) unit]
        [(LinuxRootedNotFound) (return Missing)]
        [_ (return (Failed result))])
      (while true
        (let
          [chunk
            (lx.linux-rooted-read-file-chunk!
              (&mut file)
              65536
              core.never-cancelled)]
          (unless (ok? chunk.operation) (return (Failed chunk.operation)))
          (set!
            buf
            (byte_buf.append-bytes buf (byte_buf.as-bytes (& chunk.bytes))))
          (when
            (> (byte_buf.len (& buf)) limit)
            (return (Failed LinuxRootedLengthMismatch)))
          (when chunk.eof (break))))
      (Found (byte_buf.to-string buf)))))

;; Exclusively create, write, flush and close one entry, then flush its
;; directory. With `admitted`, the stage copies the source's permissions.
(define (write-entry
  [dir : (& lx.FsLinuxRootedDirectory)]
  [name : (& str)]
  [data : (& data-l str)]
  [source : (& lx.FsLinuxRootedSourceSnapshot)]
  [admitted : bool]) : lx.FsLinuxRootedResult
  (with
    ([file
        (lx.linux-rooted-create-file dir name core.never-cancelled)
        lx.cleanup-linux-rooted-file])
    (let
      [created : lx.FsLinuxRootedResult (lx.linux-rooted-file-result (& file))]
      [bytes : (& data-l bytes) (byte_buf.str-as-bytes data)]
      (unless (ok? created) (return created))
      (let
        [finish : lx.FsLinuxRootedFinishResult
          (if admitted
            (lx.linux-rooted-file-finish-with-source-permissions!
              (&mut file)
              bytes
              (byte_buf.bytes-length bytes)
              source
              true
              core.never-cancelled)
            (lx.linux-rooted-file-finish!
              (&mut file)
              bytes
              (byte_buf.bytes-length bytes)
              LinuxRootedRegularFile
              true
              core.never-cancelled))]
        (cond
          [(not (ok? finish.operation)) finish.operation]
          [(not (ok? finish.close)) finish.close]
          [else (lx.linux-rooted-directory-flush dir core.never-cancelled)])))))

(define (s-digest
  [session : (& session-l Session)]
  [path : (& str)]
  [name : (& str)]) : String
  (match (read-entry (s-dir session path) name core.max-record-bytes)
    [(Found text) (core.hex-digest (byte_buf.str-as-bytes (& text)))]
    [(Missing) "missing"]
    [(Failed _) "unreadable"]))

(define (s-unlink
  [session : (& session-l Session)]
  [path : (& str)]
  [name : (& str)]) : bool
  (match (lx.linux-rooted-unlink-entry
    (s-dir session path)
    name
    core.never-cancelled)
    [(LinuxRootedOk) true]
    [(LinuxRootedNotFound) true]
    [_ false]))

(define (s-flush [session : (& session-l Session)] [path : (& str)]) : bool
  (ok?
    (lx.linux-rooted-directory-flush (s-dir session path) core.never-cancelled)))

;; Replace `to` with `from` within one directory, then flush it.
(define (s-rename
  [session : (& session-l Session)]
  [path : (& str)]
  [from : (& str)]
  [to : (& str)]) : lx.FsLinuxRootedResult
  (let
    [dir (s-dir session path)]
    [result : lx.FsLinuxRootedResult
      (lx.linux-rooted-rename-replace dir from dir to core.never-cancelled)]
    (if (ok? result)
      (lx.linux-rooted-directory-flush dir core.never-cancelled)
      result)))

(define (s-snapshot
  [session : (& session-l Session)]
  [path : (& str)]
  [name : (& str)]) : lx.FsLinuxRootedSourceSnapshot
  (with
    ([file
        (lx.linux-rooted-reopen-file (s-dir session path) name session.cancel)
        lx.cleanup-linux-rooted-read-file])
    (lx.linux-rooted-read-file-source-snapshot (& file) session.cancel)))

;; Write a record as `.next` and rename it into place. The caller flushes the
;; directory: a rename that happened must not be reported as one that did not.
(define (publish-record
  [session : (& session-l Session)]
  [path : (& str)]
  [text : (& str)]
  [replace : bool]) : bool
  (let
    [dir (s-dir session path)]
    [none : lx.FsLinuxRootedSourceSnapshot
      (lx.linux-rooted-failed-source-snapshot LinuxRootedClosed)]
    (and
      (s-unlink session path (& core.journal-next-name))
      (ok? (write-entry dir (& core.journal-next-name) text (& none) false))
      (ok?
        (if replace
          (lx.linux-rooted-rename-replace
            dir
            (& core.journal-next-name)
            dir
            (& core.journal-name)
            core.never-cancelled)
          (lx.linux-rooted-rename-no-replace
            dir
            (& core.journal-next-name)
            dir
            (& core.journal-name)
            core.never-cancelled))))))

;; Rooted admission: regular, single-link, owned, plain-mode, unaliased and
;; byte-identical to the caller's original.
(define (admit
  [session : (& session-l Session)]
  [checked : (& checked-l core.Plan)]
  [candidates : (& candidates-l candidate_vec.Vec)]
  [snapshots : (&mut snapshots-l snapshot_vec.Vec)]) : core.Step
  (let
    [dests (dest_vec.view (& checked.dests))]
    [inputs (candidate_vec.view candidates)]
    (for [p (iterator.range 0 (length dests))]
      (let
        [d (& (array-ref dests p))]
        [path : String (core.dest-path d)]
        [snapshot : lx.FsLinuxRootedSourceSnapshot
          (s-snapshot session (& d.parent) (& d.name))]
        [result : lx.FsLinuxRootedResult
          (lx.linux-rooted-source-result (& snapshot))]
        (cond
          [(not (ok? result))
            (return (Err (Invalid (failure (& path) result))))]
          [(or
              (!= (lx.linux-rooted-source-links (& snapshot)) (cast 1 : u64))
              (!= snapshot.owner (lx.linux-rooted-effective-user))
              (!=
                (bit-and
                  (lx.linux-rooted-source-permissions (& snapshot))
                  (bit-not 511))
                0))
            (return
              (Err
                (Unsupported
                  (str_cat.str-cat (& path) ": unsupported metadata"))))]
          [else unit])
        (let
          [prior (snapshot_vec.view snapshots)]
          (for [q (iterator.range 0 (length prior))]
            (when
              (lx.linux-rooted-source-same-file?
                (& (array-ref prior q))
                (& snapshot))
              (return
                (Err
                  (Invalid
                    (str_cat.str-cat (& path) ": aliases another destination")))))))
        (unless
          (string.eq
            (& (s-digest session (& d.parent) (& d.name)))
            (&
              (core.hex-digest
                (byte_buf.str-as-bytes
                  (& (array-ref inputs d.candidate).original)))))
          (return (Err (Stale path))))
        (snapshot_vec.push-ref! snapshots snapshot))))
  (Ok))

(define (new-tx) : String
  (let
    [buf : byte_buf.ByteBuf
      (byte_buf.append-bytes
        (byte_buf.new)
        (byte_buf.str-as-bytes "0123456789abcdef"))]
    (match (random.fill-random! (byte_buf.as-mut-bytes (&mut buf)))
      [(OkFillRandom)
        (let
          [hex : String (core.hex-digest (byte_buf.as-bytes (& buf)))]
          (string.copy (string.substring-view (& hex) 0 32)))]
      [(ErrFillRandom _) ""])))

;; Open (and with `guard`, lock) every planned directory.
(define (open-plan!
  [session : (&mut session-l Session)]
  [root : (& str)]
  [checked : (& checked-l core.Plan)]
  [guard : bool]) : core.Step
  (let
    [dirs (string_vec.view (& checked.dirs))]
    (for [i (iterator.range 0 (length dirs))]
      (try (open-dir! session root (& (array-ref dirs i)) guard))))
  (Ok))

(define (fault! [session : (& session-l Session)] [step : i64] [index : i64]) : core.Step
  (match (session.fault step index)
    [(Continue) (Ok)]
    [(Fail) (Err (RolledBack "injected failure"))]
    [(Crash) (Err Interrupted)]))

;; Restore each of the first `count` destinations holding its new bytes from
;; its verified backup. Idempotent, so commit rollback and recovery share it.
(define (restore-all
  [session : (& session-l Session)]
  [checked : (& checked-l core.Plan)]
  [journal : (& journal-l core.Record)]
  [count : i64]) : core.Step
  (let
    [dests (dest_vec.view (& checked.dests))]
    [entries (entry_vec.view (& journal.entries))]
    (for [p (iterator.range 0 count)]
      (let
        [d (& (array-ref dests p))]
        [e (& (array-ref entries p))]
        [backup : String (core.owned-name (& journal.tx) p ".old")]
        [current : String (s-digest session (& d.parent) (& d.name))]
        (try (fault! session core.step-restore p))
        (unless
          (or
            (string.eq (& current) (& e.old))
            (and
              (string.eq (& current) (& e.new))
              (string.eq
                (& (s-digest session (& d.parent) (& backup)))
                (& e.old))
              (ok? (s-rename session (& d.parent) (& backup) (& d.name)))
              (string.eq
                (& (s-digest session (& d.parent) (& d.name)))
                (& e.old))))
          (return (Err (RecoveryRequired (core.dest-path d))))))))
  (Ok))

;; Remove the journal first, then every owned entry and pointer.
(define (finish
  [session : (& session-l Session)]
  [checked : (& checked-l core.Plan)]
  [tx : (& str)]
  [done : core.Outcome]) : core.Outcome
  (let
    [coord : String (core.coordinator checked)]
    [clean : bool
      (and
        (s-unlink session (& coord) (& core.journal-name))
        (s-unlink session (& coord) (& core.journal-next-name))
        (s-flush session (& coord)))]
    [dests (dest_vec.view (& checked.dests))]
    [dirs (string_vec.view (& checked.dirs))]
    (match (session.fault core.step-cleanup 0)
      [(Continue) unit]
      [(Fail) (set! clean false)]
      [(Crash) (return Interrupted)])
    (for [p (iterator.range 0 (length dests))]
      (let
        [d (& (array-ref dests p))]
        (set!
          clean
          (and
            clean
            (s-unlink session (& d.parent) (& (core.owned-name tx p ".new")))
            (s-unlink session (& d.parent) (& (core.owned-name tx p ".old")))))))
    (for [i (iterator.range 0 (length dirs))]
      (set!
        clean
        (and
          clean
          (s-unlink session (& (array-ref dirs i)) (& core.pointer-name))
          (s-flush session (& (array-ref dirs i))))))
    (if clean
      done
      (CleanupFailed (core.shown (& coord))))))

(define (staged
  [session : (& session-l Session)]
  [d : (& core.Dest)]
  [name : (& str)]
  [data : (& str)]
  [digest : (& str)]
  [snapshot : (& lx.FsLinuxRootedSourceSnapshot)]) : core.Step
  (let
    [result : lx.FsLinuxRootedResult
      (write-entry (s-dir session (& d.parent)) name data snapshot true)]
    (cond
      [(not (ok? result))
        (Err (RolledBack (failure (& (core.dest-path d)) result)))]
      [(not (string.eq (& (s-digest session (& d.parent) name)) digest))
        (Err
          (RolledBack (failure (& (core.dest-path d)) LinuxRootedSourceChanged)))]
      [else (Ok)])))

;; Pointers, then verified stages and backups, then the restore-old journal.
(define (prepare
  [session : (& session-l Session)]
  [checked : (& checked-l core.Plan)]
  [candidates : (& candidates-l candidate_vec.Vec)]
  [snapshots : (& snapshots-l snapshot_vec.Vec)]
  [journal : (& journal-l core.Record)]) : core.Step
  (let
    [dirs (string_vec.view (& checked.dirs))]
    [dests (dest_vec.view (& checked.dests))]
    [inputs (candidate_vec.view candidates)]
    [snaps (snapshot_vec.view snapshots)]
    [entries (entry_vec.view (& journal.entries))]
    [coord : String (core.coordinator checked)]
    [none : lx.FsLinuxRootedSourceSnapshot
      (lx.linux-rooted-failed-source-snapshot LinuxRootedClosed)]
    (for [i (iterator.range 0 (length dirs))]
      (let
        [path (& (array-ref dirs i))]
        [pointer : core.Record
          (core.Record (string.copy (& journal.tx)) 0 (entry_vec.new))]
        (for [p (iterator.range 0 (length dests))]
          (when
            (string.eq (& (array-ref dests p).parent) path)
            (entry_vec.push-ref! (&mut pointer.entries) (core.Entry p "" "" ""))))
        (try (fault! session core.step-pointer i))
        (let
          [result : lx.FsLinuxRootedResult
            (write-entry
              (s-dir session path)
              (& core.pointer-name)
              (&
                (core.encode
                  (& core.pointer-header)
                  (& pointer)
                  (- (core.depth path) (core.depth (& coord)))))
              (& none)
              false)]
          (unless
            (ok? result)
            (return (Err (RolledBack (failure (& (core.shown path)) result))))))))
    (for [p (iterator.range 0 (length dests))]
      (let
        [d (& (array-ref dests p))]
        [c (& (array-ref inputs d.candidate))]
        [e (& (array-ref entries p))]
        [snapshot (& (array-ref snaps p))]
        (try (fault! session core.step-stage p))
        (try
          (staged
            session
            d
            (& (core.owned-name (& journal.tx) p ".new"))
            (& c.replacement)
            (& e.new)
            snapshot))
        (try (fault! session core.step-backup p))
        (try
          (staged
            session
            d
            (& (core.owned-name (& journal.tx) p ".old"))
            (& c.original)
            (& e.old)
            snapshot))))
    (try (fault! session core.step-journal 0))
    (if (and
      (publish-record
        session
        (& coord)
        (& (core.encode (& core.journal-header) journal 0))
        false)
      (s-flush session (& coord)))
      (Ok)
      (Err (RolledBack (core.shown (& coord)))))))

;; Re-check one destination against its admitted file and original bytes
;; immediately before replacing it, then verify the new bytes.
(define (replace-one
  [session : (& session-l Session)]
  [d : (& core.Dest)]
  [e : (& core.Entry)]
  [admitted : (& lx.FsLinuxRootedSourceSnapshot)]
  [tx : (& str)]
  [p : i64]) : core.Step
  (try (fault! session core.step-replace p))
  (unless
    (and
      (lx.linux-rooted-source-same-file?
        admitted
        (& (s-snapshot session (& d.parent) (& d.name))))
      (string.eq (& (s-digest session (& d.parent) (& d.name))) (& e.old)))
    (return (Err (Stale (core.dest-path d)))))
  (let
    [result : lx.FsLinuxRootedResult
      (s-rename
        session
        (& d.parent)
        (& (core.owned-name tx p ".new"))
        (& d.name))]
    (unless
      (ok? result)
      (return (Err (RolledBack (failure (& (core.dest-path d)) result))))))
  (try (fault! session core.step-replaced p))
  (if (string.eq (& (s-digest session (& d.parent) (& d.name))) (& e.new))
    (Ok)
    (Err (RolledBack (core.dest-path d)))))

;; Undo the first `count` replacements and clean up, or leave the record for
;; recovery when interrupted.
(define (abort
  [session : (& session-l Session)]
  [checked : (& checked-l core.Plan)]
  [journal : (& journal-l core.Record)]
  [count : i64]
  [outcome : core.Outcome]) : core.Outcome
  (match outcome
    [(Interrupted) Interrupted]
    [_
      (match (restore-all session checked journal count)
        [(Err failed) failed]
        [(Ok) (finish session checked (& journal.tx) outcome)])]))

;; Replace every destination in order, then decide keep-new. Once keep-new is
;; renamed into place the transaction is committed: a later failure keeps it.
(define (cutover
  [session : (& session-l Session)]
  [checked : (& checked-l core.Plan)]
  [snapshots : (& snapshots-l snapshot_vec.Vec)]
  [journal : (& journal-l core.Record)]) : core.Outcome
  (let
    [dests (dest_vec.view (& checked.dests))]
    [entries (entry_vec.view (& journal.entries))]
    [snaps (snapshot_vec.view snapshots)]
    [coord : String (core.coordinator checked)]
    (for [p (iterator.range 0 (length dests))]
      (match (replace-one
        session
        (& (array-ref dests p))
        (& (array-ref entries p))
        (& (array-ref snaps p))
        (& journal.tx)
        p)
        [(Ok) unit]
        [(Err (Stale path))
          (return (abort session checked journal p (Stale path)))]
        [(Err outcome) (return (abort session checked journal (+ p 1) outcome))]))
    (match (fault! session core.step-decision 0)
      [(Ok) unit]
      [(Err outcome)
        (return (abort session checked journal (length dests) outcome))])
    (unless
      (publish-record
        session
        (& coord)
        (& (core.encode (& core.journal-header) journal 1))
        true)
      (return
        (abort
          session
          checked
          journal
          (length dests)
          (RolledBack (core.shown (& coord))))))
    (match (session.fault core.step-decided 0)
      [(Crash) Interrupted]
      [(Fail) (CleanupFailed (core.shown (& coord)))]
      [(Continue)
        (if (s-flush session (& coord))
          (finish session checked (& journal.tx) Committed)
          (CleanupFailed (core.shown (& coord))))])))

(define (build-journal
  [checked : (& checked-l core.Plan)]
  [candidates : (& candidates-l candidate_vec.Vec)]
  [tx : String]) : core.Record
  (let
    [journal : core.Record (core.Record tx 0 (entry_vec.new))]
    [dests (dest_vec.view (& checked.dests))]
    [inputs (candidate_vec.view candidates)]
    [coord : String (core.coordinator checked)]
    (for [p (iterator.range 0 (length dests))]
      (let
        [d (& (array-ref dests p))]
        [c (& (array-ref inputs d.candidate))]
        (entry_vec.push-ref!
          (&mut journal.entries)
          (core.Entry
            p
            (core.hex-digest (byte_buf.str-as-bytes (& c.original)))
            (core.hex-digest (byte_buf.str-as-bytes (& c.replacement)))
            (core.relative (& (core.dest-path d)) (& coord))))))
    journal))

(define (check-idle
  [session : (& session-l Session)]
  [checked : (& checked-l core.Plan)]) : core.Step
  (let
    [dirs (string_vec.view (& checked.dirs))]
    (for [i (iterator.range 0 (length dirs))]
      (match (read-entry
        (s-dir session (& (array-ref dirs i)))
        (& core.pointer-name)
        0)
        [(Missing) unit]
        [_
          (return (Err (RecoveryRequired (core.shown (& (array-ref dirs i))))))])))
  (Ok))

(define (new-session
  [fault : (-> i64 i64 core.Fault)]
  [cancel : (-> bool)]
  [deadline-ms : i64]) : Session
  (Session
    fault
    cancel
    deadline-ms
    (string_vec.new)
    (directory_vec.new)
    (string_vec.new)
    (guard_vec.new)))

(define (preflight
  [root : (& str)]
  [checked : (& checked-l core.Plan)]
  [candidates : (& candidates-l candidate_vec.Vec)]) : core.Outcome
  (with
    ([session
        (new-session core.no-faults core.never-cancelled 0)
        cleanup-session])
    (settle (open-plan! (&mut session) root checked false))
    (let
      [snapshots : snapshot_vec.Vec (snapshot_vec.new)]
      (match (admit (& session) checked candidates (&mut snapshots))
        [(Err outcome) outcome]
        [(Ok) Ready]))))

(define (commit
  [root : (& str)]
  [checked : (& checked-l core.Plan)]
  [candidates : (& candidates-l candidate_vec.Vec)]
  [fault : (-> i64 i64 core.Fault)]
  [cancel : (-> bool)]
  [deadline-ms : i64]) : core.Outcome
  (with
    ([held (new-session fault cancel deadline-ms) cleanup-session])
    (let
      [done : core.Outcome (commit-held (&mut held) root checked candidates)]
      (release! (&mut held))
      done)))

(define (commit-held
  [session : (&mut session-l Session)]
  [root : (& str)]
  [checked : (& checked-l core.Plan)]
  [candidates : (& candidates-l candidate_vec.Vec)]) : core.Outcome
  (let
    [snapshots : snapshot_vec.Vec (snapshot_vec.new)]
    [tx : String (new-tx)]
    (settle (open-plan! session root checked true))
    (settle (check-idle session checked))
    (settle (admit session checked candidates (&mut snapshots)))
    (when
      (= (string.string-length (& tx)) 0)
      (return (RolledBack "transaction id unavailable")))
    (let
      [journal : core.Record (build-journal checked candidates tx)]
      (match (prepare session checked candidates (& snapshots) (& journal))
        [(Err (Interrupted)) Interrupted]
        [(Err outcome) (finish session checked (& journal.tx) outcome)]
        [(Ok) (cutover session checked (& snapshots) (& journal))]))))

;; Without a journal, drop the orphans of `pointer` (in `path`) and of the
;; same transaction in its coordinator, which may name no destination of the
;; caller; other directories' orphans resolve when they are recovered.
(define (clean-orphans
  [session : (& session-l Session)]
  [path : (& str)]
  [coord : (& str)]
  [pointer : (& pointer-l core.Record)]) : core.Outcome
  (let
    [done : core.Outcome (clean-orphan session path pointer)]
    (match done
      [(Recovered)
        (if (string.eq path coord)
          done
          (match (read-pointer session coord)
            [(Ok other)
              (if (string.eq (& other.tx) (& pointer.tx))
                (clean-orphan session coord (& other))
                done)]
            [(Err _) done]))]
      [_ done])))

;; Without a journal no destination changed: drop the pointer's owned entries.
(define (clean-orphan
  [session : (& session-l Session)]
  [path : (& str)]
  [pointer : (& pointer-l core.Record)]) : core.Outcome
  (let
    [owned (entry_vec.view (& pointer.entries))]
    (for [i (iterator.range 0 (length owned))]
      (let
        [p : i64 (array-ref owned i).index]
        (unless
          (and
            (s-unlink
              session
              path
              (& (core.owned-name (& pointer.tx) p ".new")))
            (s-unlink
              session
              path
              (& (core.owned-name (& pointer.tx) p ".old"))))
          (return (CleanupFailed (core.shown path))))))
    (if (and
      (s-unlink session path (& core.pointer-name))
      (s-flush session path))
      Recovered
      (CleanupFailed (core.shown path)))))

(define (read-pointer [session : (& session-l Session)] [path : (& str)]) : core.RecordResult
  (match (read-entry
    (s-dir session path)
    (& core.pointer-name)
    core.max-record-bytes)
    [(Found text) (core.decode (& text) (& core.pointer-header))]
    [(Missing) (Err "")]
    [(Failed _) (Err "pointer")]))

;; Levels from directory `dir` (opened as given) up to the coordinator its
;; pointer names; -1 without a pointer or an openable directory, 0 when the
;; pointer is unreadable so that `recover` reports it. Unguarded: it only
;; locates the root that `recover` then resolves under the guards.
(define (pending-levels [dir : (& str)]) : i64
  (with
    ([held
        (lx.linux-rooted-open-root dir core.never-cancelled)
        lx.cleanup-linux-rooted-directory])
    (if (ok? (lx.linux-rooted-directory-result (& held)))
      (match (read-entry (& held) (& core.pointer-name) core.max-record-bytes)
        [(Found text)
          (match (core.decode (& text) (& core.pointer-header))
            [(Ok pointer) pointer.value]
            [(Err _) 0])]
        [(Missing) -1]
        [(Failed _) 0])
      -1)))

(define (recover
  [root : (& str)]
  [path : (& str)]
  [fault : (-> i64 i64 core.Fault)]
  [cancel : (-> bool)]
  [deadline-ms : i64]) : core.Outcome
  (with
    ([held (new-session fault cancel deadline-ms) cleanup-session])
    (let
      [done : core.Outcome (recover-held (&mut held) root path)]
      (release! (&mut held))
      done)))

(define (recover-held
  [session : (&mut session-l Session)]
  [root : (& str)]
  [path : (& str)]) : core.Outcome
  (let
    [required : core.Outcome (RecoveryRequired (core.shown path))]
    (settle (open-dir! session root path true))
    (let
      [pointer : core.Record
        (match (read-pointer session path)
          [(Ok pointer) pointer]
          [(Err message)
            (return
              (if (= (string.string-length (& message)) 0)
                Unchanged
                required))])]
      [coord : String (core.ancestor path pointer.value)]
      (when (string.eq (& coord) "?") (return required))
      (settle (open-dir! session root (& coord) true))
      (unless
        (s-unlink session (& coord) (& core.journal-next-name))
        (return required))
      (let
        [journal : core.Record
          (match (read-entry
            (s-dir session (& coord))
            (& core.journal-name)
            core.max-record-bytes)
            [(Missing)
              (return (clean-orphans session path (& coord) (& pointer)))]
            [(Failed _) (return required)]
            [(Found text)
              (match (core.decode (& text) (& core.journal-header))
                [(Ok journal) journal]
                [(Err _) (return required)])])]
        [checked : core.Plan
          (match (core.journal-plan (& journal) (& coord))
            [(Ok checked) checked]
            [(Err outcome) (return outcome)])]
        [dirs (string_vec.view (& checked.dirs))]
        [dests (dest_vec.view (& checked.dests))]
        [entries (entry_vec.view (& journal.entries))]
        (unless (string.eq (& journal.tx) (& pointer.tx)) (return required))
        (settle (open-plan! session root (& checked) true))
        (for [i (iterator.range 0 (length dirs))]
          (match (read-pointer session (& (array-ref dirs i)))
            [(Ok other)
              (unless (string.eq (& other.tx) (& journal.tx)) (return required))]
            [(Err _) (return required)]))
        (if (= journal.value 1)
          (for [p (iterator.range 0 (length dests))]
            (let
              [d (& (array-ref dests p))]
              (unless
                (string.eq
                  (& (s-digest session (& d.parent) (& d.name)))
                  (& (array-ref entries p).new))
                (return (RecoveryRequired (core.dest-path d))))))
          (settle (restore-all session (& checked) (& journal) (length dests))))
        (finish session (& checked) (& journal.tx) Recovered)))))