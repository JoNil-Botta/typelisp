;; rewrite_tx_windows.tl - Windows rooted effects of the rewrite transaction.
;;
;; Implements the effects contract documented in rewrite_tx_linux.tl, one
;; function for one function, through retained rooted directories
;; (stdlib.fs_rooted_windows); a session names each directory by its
;; root-relative path.
;;
;; Platform policy:
;; - Admission: a regular, non-reparse file with one link whose attributes
;;   the source policy admits; identity is the volume serial and 128-bit
;;   file ID, and two destinations naming one file are refused.
;; - Guards: a LockFileEx sidecar, removed before it is released, with the
;;   Linux deadline, retry and stale-guard classification.
;; - Durability: Windows offers no directory-entry crash-durability promise,
;;   so a directory flush reports Unsupported and counts as done; file data
;;   is still flushed, and the journal and recovery still decide restore-old
;;   or keep-new. Every other failure stays a failure.
;; - A rename or unlink is decided by its operation: the close of the
;;   handle that performed it cannot undo it.
(import rewrite_tx_core as core)
(import stdlib.byte_buf)
(import stdlib.fs_rooted_windows as win)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.time)
(import stdlib.vector)
(import (vector.vector String) as string_vec)
(import (vector.vector win.Directory core) as directory_vec)
(import (vector.vector win.Guard core) as guard_vec)
(import (vector.vector Admitted core) as admitted_vec)

;; An admitted destination's snapshot. win.SourceSnapshot holds a C-layout
;; FileId that a vector cannot zero-initialize, so its fields are kept here.
(defstruct Admitted
  (volume u64)
  (low u64)
  (high u64)
  (length i64)
  (links u64)
  (attributes u32))

(define (admitted-entry [snapshot : (& win.SourceSnapshot)]) : Admitted
  (Admitted
    snapshot.id.volume
    snapshot.id.low
    snapshot.id.high
    snapshot.length
    snapshot.links
    snapshot.attributes))

(define (admitted-snapshot [entry : (& Admitted)]) : win.SourceSnapshot
  (win.SourceSnapshot
    win.Ok
    (win.FileId entry.volume entry.low entry.high)
    entry.length
    entry.links
    entry.attributes))

(defstruct Session
  (:cleanup cleanup-session)
  (fault (-> i64 i64 core.Fault))
  (cancel (-> bool))
  (deadline-ms i64)
  (paths string_vec.Vec)
  (dirs directory_vec.Vec (:owned))
  (guard-paths string_vec.Vec)
  (guards guard_vec.Vec (:owned))
  (admitted admitted_vec.Vec))

;; UTF-16 unit budget of one entry name.
(define name-budget : i64
  255)

;; Bytes requested per read.
(define chunk-bytes : i64
  4096)

(define (ok? [result : win.Outcome]) : bool
  (win.ok-outcome? result))

;; An operation and its close: the first failure, else Ok. Closed in the
;; close slot means no close was needed.
(define (settled [status : win.Status]) : win.Outcome
  (cond
    [(not (ok? status.operation)) status.operation]
    [(ok? status.close) win.Ok]
    [else
      (match status.close
        [(Closed) win.Ok]
        [_ status.close])]))

;; The Linux wording wherever the meaning is the same.
(define (result-name [result : win.Outcome]) : String
  (match result
    [(NotFound) "not found"]
    [(UnsafeResolution) "unsafe resolution"]
    [(WrongKind) "not a regular file"]
    [(PermissionDenied) "permission denied"]
    [(LockConflict) "locked by another writer"]
    [(Cancelled) "cancelled"]
    [(AttributesUnsupported) "unsupported metadata"]
    [(SourceChanged) "verification failed"]
    [(AttributeMismatch) "verification failed"]
    [(SharingViolation) "in use by another process"]
    [_ "i/o failure"]))

(define (failure [path : (& str)] [result : win.Outcome]) : String
  (str_cat.str-cat path ": " (result-name result)))

(define (effect [result : win.Outcome]) : core.Effect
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
    (admitted_vec.new)))

(define (dir-result [dir : (& win.Directory)]) : win.Outcome
  (win.directory-status dir).operation)

;; Open the directory named by `path` from `start` below `parent`.
(define (walk [parent : (& win.Directory)] [path : (& str)] [start : i64]) : win.Directory
  (let
    [slash : i64 (string.index-of-byte path start (cast '/' : u8))]
    [end : i64
      (if (< slash 0)
        (string.string-length path)
        slash)]
    [next : win.Directory
      (win.reopen-directory
        parent
        (string.substring-view path start (- end start))
        name-budget
        core.never-cancelled)]
    (if (or (< slash 0) (not (ok? (dir-result (& next)))))
      next
      (with ([held next win.drop-directory]) (walk (& held) path (+ end 1))))))

;; The session's open directory for root-relative `path`.
(define (s-dir [session : (& session-l Session)] [path : (& str)]) : (&
    session-l
    win.Directory)
  (let
    [dirs (directory_vec.view (& session.dirs))]
    (& (array-ref dirs (core.dir-index (& session.paths) path)))))

;; `path` below `root`, or the root itself for "".
(define (open-path [root : (& str)] [path : (& str)] [cancel : (-> bool)]) : win.Directory
  (let
    [top : win.Directory (win.open-root root cancel)]
    (if (or (= (string.string-length path) 0) (not (ok? (dir-result (& top)))))
      top
      (with ([held top win.drop-directory]) (walk (& held) path 0)))))

;; Open `path` below `root` once per session; with `guard`, also lock it.
(define (open-dir!
  [session : (&mut session-l Session)]
  [root : (& str)]
  [path : (& str)]
  [guard : bool]) : core.Step
  (when (>= (core.dir-index (& session.paths) path) 0) (return (Ok)))
  (let
    [dir : win.Directory (open-path root path session.cancel)]
    [result : win.Outcome (dir-result (& dir))]
    (string_vec.push-ref! (&mut session.paths) (string.copy path))
    (directory_vec.push-ref! (&mut session.dirs) dir)
    (cond
      [(not (ok? result))
        (Err (Invalid (failure (& (core.shown path)) result)))]
      [guard (acquire session path)]
      [else (Ok)])))

;; Release a guard's lock now. Its close releases the lock even when the
;; unlock fails, so neither outcome changes what follows.
(define (unlock! [guard : (&mut win.Guard)]) : unit
  (let
    [_release : win.GuardRelease (win.guard-release! guard)]
    unit))

;; One nonblocking attempt per slice until the absolute monotonic deadline.
;; Holders unlink the guard before they release it, so a lock taken on a file
;; that no longer has the guard's name serializes nothing: drop it and retry.
(define (acquire [session : (&mut session-l Session)] [path : (& str)]) : core.Step
  (while true
    (let
      [guard : win.Guard
        (win.guard-acquire
          (s-dir session path)
          (& core.guard-name)
          name-budget
          session.cancel)]
      [locked : bool (ok? (win.guard-status (& guard)).operation)]
      [result : win.Outcome
        (if locked
          (settled
            (win.guard-revalidate
              (s-dir session path)
              (& core.guard-name)
              name-budget
              (& guard)
              session.cancel))
          (win.guard-status (& guard)).operation)]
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
              [(NotFound) true]
              [(IdentityChanged) true]
              [_ false]))]
        [busy : bool
          (match result
            [(LockConflict) true]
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
                    [(Cancelled)
                      (Conflict (failure (& (core.shown path)) result))]
                    [_ (Invalid (failure (& (core.shown path)) result))])])))))
      (match result
        [(LockConflict)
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

;; Read one regular entry with a byte bound; reparse points and directories
;; fail.
(define (read-file [dir : (& win.Directory)] [name : (& str)] [limit : i64]) : core.Read
  (with
    ([reader
        (win.open-reader dir name name-budget core.never-cancelled)
        win.drop-reader])
    (let
      [result : win.Outcome (win.reader-status (& reader)).operation]
      [buf : byte_buf.ByteBuf (byte_buf.new)]
      [storage : byte_buf.ByteBuf (byte_buf.new)]
      (match result
        [(Ok) unit]
        [(NotFound) (return Missing)]
        [_ (return Unreadable)])
      (for [_i (iterator.range 0 chunk-bytes)]
        (set! storage (byte_buf.push storage (cast 0 : u8))))
      (while true
        (match (win.read-into!
          (&mut reader)
          (byte_buf.as-mut-bytes (&mut storage))
          chunk-bytes
          core.never-cancelled)
          [(Progress n)
            (set!
              buf
              (byte_buf.append-bytes-range
                buf
                (byte_buf.as-bytes (& storage))
                0
                n))
            (when (> (byte_buf.len (& buf)) limit) (return Unreadable))]
          [(EndOfFile) (break)]
          [_ (return Unreadable)]))
      (Found (byte_buf.to-string buf)))))

;; A live directory reports Unsupported: see the durability policy above.
(define (flush [dir : (& win.Directory)]) : win.Outcome
  (let
    [result : win.Outcome (win.flush-directory dir core.never-cancelled)]
    (match result
      [(Unsupported) win.Ok]
      [_ result])))

;; Exclusively create, write, flush and close one entry, then flush its
;; directory. With `source`, the stage carries the source's attributes.
(define (write-file
  [dir : (& win.Directory)]
  [name : (& str)]
  [data : (& data-l str)]
  [source : (& win.SourceSnapshot)]
  [admitted : bool]) : win.Outcome
  (with
    ([file
        (win.create-file dir name name-budget core.never-cancelled)
        win.drop-file])
    (let
      [created : win.Outcome (win.file-status (& file)).operation]
      [bytes : (& data-l bytes) (byte_buf.str-as-bytes data)]
      (unless (ok? created) (return created))
      (let
        [finished : win.Outcome
          (settled
            (if admitted
              (win.finish-with-source-attributes!
                (&mut file)
                bytes
                (byte_buf.bytes-length bytes)
                source
                true
                core.never-cancelled)
              (win.finish!
                (&mut file)
                bytes
                (byte_buf.bytes-length bytes)
                false
                true
                core.never-cancelled).status))]
        (if (ok? finished)
          (flush dir)
          finished)))))

(define (read-entry
  [session : (& session-l Session)]
  [path : (& str)]
  [name : (& str)]
  [limit : i64]) : core.Read
  (read-file (s-dir session path) name limit))

(define (read-entry-unguarded [dir : (& str)] [name : (& str)] [limit : i64]) : core.Read
  (with
    ([held (win.open-root dir core.never-cancelled) win.drop-directory])
    (if (ok? (dir-result (& held)))
      (read-file (& held) name limit)
      Missing)))

(define (write-entry
  [session : (& session-l Session)]
  [path : (& str)]
  [name : (& str)]
  [data : (& str)]) : core.Effect
  (let
    [none : win.SourceSnapshot (win.failed-source-snapshot win.Closed)]
    (effect (write-file (s-dir session path) name data (& none) false))))

(define (write-stage
  [session : (& session-l Session)]
  [path : (& str)]
  [name : (& str)]
  [data : (& str)]
  [p : i64]) : core.Effect
  (let
    [admitted (admitted_vec.view (& session.admitted))]
    [source : win.SourceSnapshot (admitted-snapshot (& (array-ref admitted p)))]
    (effect (write-file (s-dir session path) name data (& source) true))))

(define (unlink-entry
  [session : (& session-l Session)]
  [path : (& str)]
  [name : (& str)]) : bool
  (match (win.unlink-entry (s-dir session path) name core.never-cancelled).operation
    [(Ok) true]
    [(NotFound) true]
    [_ false]))

(define (flush-dir [session : (& session-l Session)] [path : (& str)]) : core.Effect
  (effect (flush (s-dir session path))))

(define (rename-entry
  [session : (& session-l Session)]
  [path : (& str)]
  [from : (& str)]
  [to : (& str)]
  [replace : bool]) : core.Effect
  (let
    [dir (s-dir session path)]
    [renamed : (Tuple win.Publication win.Outcome)
      (if replace
        (win.rename-entry-replace dir from dir to)
        (win.rename-entry-no-replace dir from dir to))]
    (effect (tuple-ref renamed 0).operation)))

(define (s-snapshot
  [session : (& session-l Session)]
  [path : (& str)]
  [name : (& str)]) : win.SourceSnapshot
  (with
    ([reader
        (win.open-reader (s-dir session path) name name-budget session.cancel)
        win.drop-reader])
    (if (ok? (win.reader-status (& reader)).operation)
      (win.source-snapshot (& reader) session.cancel)
      (win.failed-source-snapshot (win.reader-status (& reader)).operation))))

;; Rooted admission: regular, non-reparse, single-link, admitted attributes
;; and unaliased by volume and file ID.
(define (admit!
  [session : (&mut session-l Session)]
  [path : (& str)]
  [parent : (& str)]
  [name : (& str)]) : core.Step
  (let
    [snapshot : win.SourceSnapshot (s-snapshot session parent name)]
    [result : win.Outcome (win.source-result (& snapshot))]
    [identified : bool
      (match result
        [(Ok) true]
        [(AttributesUnsupported) true]
        [_ false])]
    (cond
      [(not identified) (return (Err (Invalid (failure path result))))]
      [(or
          (not (ok? result))
          (!= (win.source-links (& snapshot)) (cast 1 : u64))
          (not
            (win.source-attributes-admitted?
              (win.source-attributes (& snapshot)))))
        (return
          (Err (Unsupported (str_cat.str-cat path ": unsupported metadata"))))]
      [else unit])
    (let
      [prior (admitted_vec.view (& session.admitted))]
      (for [q (iterator.range 0 (length prior))]
        (when
          (win.source-same-file?
            (& (admitted-snapshot (& (array-ref prior q))))
            (& snapshot))
          (return
            (Err
              (Invalid (str_cat.str-cat path ": aliases another destination")))))))
    (admitted_vec.push-ref!
      (&mut session.admitted)
      (admitted-entry (& snapshot))))
  (Ok))

(define (same-admitted?
  [session : (& session-l Session)]
  [p : i64]
  [parent : (& str)]
  [name : (& str)]) : bool
  (let
    [admitted (admitted_vec.view (& session.admitted))]
    (win.source-same-file?
      (& (admitted-snapshot (& (array-ref admitted p))))
      (& (s-snapshot session parent name)))))