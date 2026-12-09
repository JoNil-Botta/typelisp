;; rewrite_tx_linux.tl - Linux rooted effects of the rewrite transaction.
;;
;; rewrite_tx_driver owns the transaction state machine and reaches the file
;; system only through the effects below; a platform module implements each
;; one with the same name and signature. Directories are named by their
;; root-relative path ("" is the root) and must have been opened with
;; `open-dir!` in the same session; entry names are plain components.
;;
;;   Session                  owned (`cleanup-session`), built by
;;                            (new-session fault cancel deadline-ms); the
;;                            driver reads only its `fault` field.
;;   (open-dir! s root path guard) : core.Step
;;       Open `path` below `root` once per session, refusing any link or
;;       escape; with `guard`, also take its exclusive guard, waiting until
;;       the deadline (Conflict when busy, stale or cancelled).
;;   (release! s)             Remove, then release, every guard taken.
;;   (read-entry s path name limit) : core.Read
;;       One regular entry of at most `limit` bytes; links fail.
;;   (read-entry-unguarded dir name limit) : core.Read
;;       The same in directory `dir` opened as given, outside any session;
;;       a directory that does not open reads as Missing.
;;   (write-entry s path name data) : core.Effect
;;       Exclusively create, write, flush and close, then flush `path`.
;;   (write-stage s path name data p) : core.Effect
;;       `write-entry` carrying admitted destination `p`'s permissions.
;;   (unlink-entry s path name) : bool   Absent counts as removed.
;;   (flush-dir s path) : core.Effect     Make `path`'s entries durable.
;;   (rename-entry s path from to replace) : core.Effect
;;       Atomically rename within `path`, replacing `to` only with `replace`;
;;       the caller flushes.
;;   (admit! s path parent name) : core.Step
;;       Admit the next destination: an unaliased regular single-link file the
;;       user owns with plain permissions; `path` names it in diagnostics.
;;   (same-admitted? s p parent name) : bool
;;       Whether `name` is still the file admitted as destination `p`.
;;
;; Every descendant step goes through retained rooted directories
;; (stdlib.fs_rooted_linux).
(import rewrite_tx_core as core)
(import stdlib.byte_buf)
(import stdlib.fs_rooted_linux as lx)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.time)
(import stdlib.vector)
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
  (guards guard_vec.Vec (:owned))
  (admitted snapshot_vec.Vec))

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

(define (effect [result : lx.FsLinuxRootedResult]) : core.Effect
  (if (ok? result)
    Done
    (Failure (result-name result))))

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
    (guard_vec.new)
    (snapshot_vec.new)))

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
      (unlink-entry session (& (array-ref paths i)) (& core.guard-name))))
  (let
    [guards (guard_vec.view-mut (&mut session.guards))]
    (for [i (iterator.range 0 (length guards))]
      (unlock! (&mut (array-ref guards i))))))

;; Read one regular entry with a byte bound; symlinks and specials fail.
(define (read-file
  [dir : (& lx.FsLinuxRootedDirectory)]
  [name : (& str)]
  [limit : i64]) : core.Read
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
        [_ (return Unreadable)])
      (while true
        (let
          [chunk
            (lx.linux-rooted-read-file-chunk!
              (&mut file)
              65536
              core.never-cancelled)]
          (unless (ok? chunk.operation) (return Unreadable))
          (set!
            buf
            (byte_buf.append-bytes buf (byte_buf.as-bytes (& chunk.bytes))))
          (when (> (byte_buf.len (& buf)) limit) (return Unreadable))
          (when chunk.eof (break))))
      (Found (byte_buf.to-string buf)))))

;; Exclusively create, write, flush and close one entry, then flush its
;; directory. With `admitted`, the stage copies the source's permissions.
(define (write-file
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

(define (read-entry
  [session : (& session-l Session)]
  [path : (& str)]
  [name : (& str)]
  [limit : i64]) : core.Read
  (read-file (s-dir session path) name limit))

(define (read-entry-unguarded [dir : (& str)] [name : (& str)] [limit : i64]) : core.Read
  (with
    ([held
        (lx.linux-rooted-open-root dir core.never-cancelled)
        lx.cleanup-linux-rooted-directory])
    (if (ok? (lx.linux-rooted-directory-result (& held)))
      (read-file (& held) name limit)
      Missing)))

(define (write-entry
  [session : (& session-l Session)]
  [path : (& str)]
  [name : (& str)]
  [data : (& str)]) : core.Effect
  (let
    [none : lx.FsLinuxRootedSourceSnapshot
      (lx.linux-rooted-failed-source-snapshot LinuxRootedClosed)]
    (effect (write-file (s-dir session path) name data (& none) false))))

(define (write-stage
  [session : (& session-l Session)]
  [path : (& str)]
  [name : (& str)]
  [data : (& str)]
  [p : i64]) : core.Effect
  (let
    [admitted (snapshot_vec.view (& session.admitted))]
    (effect
      (write-file
        (s-dir session path)
        name
        data
        (& (array-ref admitted p))
        true))))

(define (unlink-entry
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

(define (flush-dir [session : (& session-l Session)] [path : (& str)]) : core.Effect
  (effect
    (lx.linux-rooted-directory-flush (s-dir session path) core.never-cancelled)))

(define (rename-entry
  [session : (& session-l Session)]
  [path : (& str)]
  [from : (& str)]
  [to : (& str)]
  [replace : bool]) : core.Effect
  (let
    [dir (s-dir session path)]
    (effect
      (if replace
        (lx.linux-rooted-rename-replace dir from dir to core.never-cancelled)
        (lx.linux-rooted-rename-no-replace dir from dir to core.never-cancelled)))))

(define (s-snapshot
  [session : (& session-l Session)]
  [path : (& str)]
  [name : (& str)]) : lx.FsLinuxRootedSourceSnapshot
  (with
    ([file
        (lx.linux-rooted-reopen-file (s-dir session path) name session.cancel)
        lx.cleanup-linux-rooted-read-file])
    (lx.linux-rooted-read-file-source-snapshot (& file) session.cancel)))

;; Rooted admission: regular, single-link, owned, plain-mode and unaliased.
(define (admit!
  [session : (&mut session-l Session)]
  [path : (& str)]
  [parent : (& str)]
  [name : (& str)]) : core.Step
  (let
    [snapshot : lx.FsLinuxRootedSourceSnapshot (s-snapshot session parent name)]
    [result : lx.FsLinuxRootedResult
      (lx.linux-rooted-source-result (& snapshot))]
    (cond
      [(not (ok? result)) (return (Err (Invalid (failure path result))))]
      [(or
          (!= (lx.linux-rooted-source-links (& snapshot)) (cast 1 : u64))
          (!= snapshot.owner (lx.linux-rooted-effective-user))
          (!=
            (bit-and
              (lx.linux-rooted-source-permissions (& snapshot))
              (bit-not 511))
            0))
        (return
          (Err (Unsupported (str_cat.str-cat path ": unsupported metadata"))))]
      [else unit])
    (let
      [prior (snapshot_vec.view (& session.admitted))]
      (for [q (iterator.range 0 (length prior))]
        (when
          (lx.linux-rooted-source-same-file?
            (& (array-ref prior q))
            (& snapshot))
          (return
            (Err
              (Invalid (str_cat.str-cat path ": aliases another destination")))))))
    (snapshot_vec.push-ref! (&mut session.admitted) snapshot))
  (Ok))

(define (same-admitted?
  [session : (& session-l Session)]
  [p : i64]
  [parent : (& str)]
  [name : (& str)]) : bool
  (let
    [admitted (snapshot_vec.view (& session.admitted))]
    (lx.linux-rooted-source-same-file?
      (& (array-ref admitted p))
      (& (s-snapshot session parent name)))))