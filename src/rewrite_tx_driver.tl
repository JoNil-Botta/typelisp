;; rewrite_tx_driver.tl - The rewrite transaction's platform-neutral state
;; machine: admission, prepare, cutover, rollback, cleanup and recovery.
;;
;; Every file-system step is a platform effect (`fx`: rewrite_tx_linux or
;; rewrite_tx_windows); the contract is documented at the top of
;; rewrite_tx_linux.tl. Fault hooks run at the same boundaries on every
;; platform.
(import rewrite_tx_core as core)
(import stdlib.byte_buf)
(import stdlib.crypto_random as random)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.time)
(import stdlib.vector)
(import (vector.vector core.Candidate core) as candidate_vec)
(import (vector.vector core.Dest) as dest_vec)
(import (vector.vector core.Entry core) as entry_vec)
(import (vector.vector String) as string_vec)
(cfg linux (import rewrite_tx_linux as fx))
(cfg windows (import rewrite_tx_windows as fx))

;; Return a refusal from an Outcome-returning entry point.
(defmacro (settle [step : Expr]) : Expr
  `(match ,step
    [(Err outcome) (return outcome)]
    [(Ok) unit]))

(define (done? [effect : core.Effect]) : bool
  (match effect
    [(Done) true]
    [(Failure _) false]))

(define (failure [path : (& str)] [reason : (& str)]) : String
  (str_cat.str-cat path ": " reason))

(define (s-digest
  [session : (& session-l fx.Session)]
  [path : (& str)]
  [name : (& str)]) : String
  (match (fx.read-entry session path name core.max-record-bytes)
    [(Found text) (core.hex-digest (byte_buf.str-as-bytes (& text)))]
    [(Missing) "missing"]
    [(Unreadable) "unreadable"]))

(define (s-flush [session : (& session-l fx.Session)] [path : (& str)]) : bool
  (done? (fx.flush-dir session path)))

;; Replace `to` with `from` within one directory, then flush it.
(define (s-rename
  [session : (& session-l fx.Session)]
  [path : (& str)]
  [from : (& str)]
  [to : (& str)]) : core.Effect
  (match (fx.rename-entry session path from to true)
    [(Done) (fx.flush-dir session path)]
    [(Failure reason) (Failure reason)]))

;; Write a record as `.next` and rename it into place. The caller flushes the
;; directory: a rename that happened must not be reported as one that did not.
(define (publish-record
  [session : (& session-l fx.Session)]
  [path : (& str)]
  [text : (& str)]
  [replace : bool]) : bool
  (and
    (fx.unlink-entry session path (& core.journal-next-name))
    (done? (fx.write-entry session path (& core.journal-next-name) text))
    (done?
      (fx.rename-entry
        session
        path
        (& core.journal-next-name)
        (& core.journal-name)
        replace))))

;; Platform admission of every destination, then byte identity with the
;; caller's original.
(define (admit
  [session : (&mut session-l fx.Session)]
  [checked : (& checked-l core.Plan)]
  [candidates : (& candidates-l candidate_vec.Vec)]) : core.Step
  (let
    [dests (dest_vec.view (& checked.dests))]
    [inputs (candidate_vec.view candidates)]
    (for [p (iterator.range 0 (length dests))]
      (let
        [d (& (array-ref dests p))]
        [path : String (core.dest-path d)]
        (try (fx.admit! session (& path) (& d.parent) (& d.name)))
        (unless
          (string.eq
            (& (s-digest session (& d.parent) (& d.name)))
            (&
              (core.hex-digest
                (byte_buf.str-as-bytes
                  (& (array-ref inputs d.candidate).original)))))
          (return (Err (Stale path)))))))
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

;; Take `path`'s guard: one platform attempt per slice until the absolute
;; monotonic deadline. A busy guard waits a slice and a stale one is retried
;; at once; past the deadline or on cancel either is a Conflict.
(define (acquire [session : (&mut session-l fx.Session)] [path : (& str)]) : core.Step
  (while true
    (let
      [attempt : core.GuardTry (fx.try-guard! session path)]
      [now : i64
        (match (time.monotonic-ms)
          [(OkTimeMs ms) ms]
          [(ErrTimeMs _) session.deadline-ms])]
      (match attempt
        [(Held) (return (Ok))]
        [(Busy reason)
          (when
            (or (>= now session.deadline-ms) (session.cancel))
            (return (Err (Conflict (failure (& (core.shown path)) (& reason))))))
          (match (time.sleep-ms (core.min 10 (- session.deadline-ms now)))
            [(OkTimeUnit) unit]
            [(ErrTimeUnit _) unit])]
        [(Stale reason)
          (when
            (or (>= now session.deadline-ms) (session.cancel))
            (return (Err (Conflict (failure (& (core.shown path)) (& reason))))))]
        [(Cancelled reason)
          (return (Err (Conflict (failure (& (core.shown path)) (& reason)))))]
        [(Failed reason)
          (return (Err (Invalid (failure (& (core.shown path)) (& reason)))))])))
  (Ok))

;; Open `path` below `root` once per session; with `guard`, also lock it.
(define (open-dir!
  [session : (&mut session-l fx.Session)]
  [root : (& str)]
  [path : (& str)]
  [guard : bool]) : core.Step
  (when (>= (core.dir-index (& session.paths) path) 0) (return (Ok)))
  (try (fx.open-dir! session root path))
  (if guard
    (acquire session path)
    (Ok)))

;; Open (and with `guard`, lock) every planned directory.
(define (open-plan!
  [session : (&mut session-l fx.Session)]
  [root : (& str)]
  [checked : (& checked-l core.Plan)]
  [guard : bool]) : core.Step
  (let
    [dirs (string_vec.view (& checked.dirs))]
    (for [i (iterator.range 0 (length dirs))]
      (try (open-dir! session root (& (array-ref dirs i)) guard))))
  (Ok))

(define (fault! [session : (& session-l fx.Session)] [step : i64] [index : i64]) : core.Step
  (match (session.fault step index)
    [(Continue) (Ok)]
    [(Fail) (Err (RolledBack "injected failure"))]
    [(Crash) (Err Interrupted)]))

;; Restore each of the first `count` destinations holding its new bytes from
;; its verified backup. Idempotent, so commit rollback and recovery share it.
(define (restore-all
  [session : (& session-l fx.Session)]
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
              (done? (s-rename session (& d.parent) (& backup) (& d.name)))
              (string.eq
                (& (s-digest session (& d.parent) (& d.name)))
                (& e.old))))
          (return (Err (RecoveryRequired (core.dest-path d))))))))
  (Ok))

;; Remove the journal first, then every owned entry and pointer.
(define (finish
  [session : (& session-l fx.Session)]
  [checked : (& checked-l core.Plan)]
  [tx : (& str)]
  [done : core.Outcome]) : core.Outcome
  (let
    [coord : String (core.coordinator checked)]
    [clean : bool
      (and
        (fx.unlink-entry session (& coord) (& core.journal-name))
        (fx.unlink-entry session (& coord) (& core.journal-next-name))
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
            (fx.unlink-entry
              session
              (& d.parent)
              (& (core.owned-name tx p ".new")))
            (fx.unlink-entry
              session
              (& d.parent)
              (& (core.owned-name tx p ".old")))))))
    (for [i (iterator.range 0 (length dirs))]
      (set!
        clean
        (and
          clean
          (fx.unlink-entry session (& (array-ref dirs i)) (& core.pointer-name))
          (s-flush session (& (array-ref dirs i))))))
    (if clean
      done
      (CleanupFailed (core.shown (& coord))))))

(define (staged
  [session : (& session-l fx.Session)]
  [d : (& core.Dest)]
  [name : (& str)]
  [data : (& str)]
  [digest : (& str)]
  [p : i64]) : core.Step
  (match (fx.write-stage session (& d.parent) name data p)
    [(Failure reason)
      (Err (RolledBack (failure (& (core.dest-path d)) (& reason))))]
    [(Done)
      (if (string.eq (& (s-digest session (& d.parent) name)) digest)
        (Ok)
        (Err
          (RolledBack (failure (& (core.dest-path d)) "verification failed"))))]))

;; Pointers, then verified stages and backups, then the restore-old journal.
(define (prepare
  [session : (& session-l fx.Session)]
  [checked : (& checked-l core.Plan)]
  [candidates : (& candidates-l candidate_vec.Vec)]
  [journal : (& journal-l core.Record)]) : core.Step
  (let
    [dirs (string_vec.view (& checked.dirs))]
    [dests (dest_vec.view (& checked.dests))]
    [inputs (candidate_vec.view candidates)]
    [entries (entry_vec.view (& journal.entries))]
    [coord : String (core.coordinator checked)]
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
        (match (fx.write-entry
          session
          path
          (& core.pointer-name)
          (&
            (core.encode
              (& core.pointer-header)
              (& pointer)
              (- (core.depth path) (core.depth (& coord))))))
          [(Done) unit]
          [(Failure reason)
            (return
              (Err (RolledBack (failure (& (core.shown path)) (& reason)))))])))
    (for [p (iterator.range 0 (length dests))]
      (let
        [d (& (array-ref dests p))]
        [c (& (array-ref inputs d.candidate))]
        [e (& (array-ref entries p))]
        (try (fault! session core.step-stage p))
        (try
          (staged
            session
            d
            (& (core.owned-name (& journal.tx) p ".new"))
            (& c.replacement)
            (& e.new)
            p))
        (try (fault! session core.step-backup p))
        (try
          (staged
            session
            d
            (& (core.owned-name (& journal.tx) p ".old"))
            (& c.original)
            (& e.old)
            p))))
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
  [session : (& session-l fx.Session)]
  [d : (& core.Dest)]
  [e : (& core.Entry)]
  [tx : (& str)]
  [p : i64]) : core.Step
  (try (fault! session core.step-replace p))
  (unless
    (and
      (fx.same-admitted? session p (& d.parent) (& d.name))
      (string.eq (& (s-digest session (& d.parent) (& d.name))) (& e.old)))
    (return (Err (Stale (core.dest-path d)))))
  (match (s-rename
    session
    (& d.parent)
    (& (core.owned-name tx p ".new"))
    (& d.name))
    [(Done) unit]
    [(Failure reason)
      (return (Err (RolledBack (failure (& (core.dest-path d)) (& reason)))))])
  (try (fault! session core.step-replaced p))
  (if (string.eq (& (s-digest session (& d.parent) (& d.name))) (& e.new))
    (Ok)
    (Err (RolledBack (core.dest-path d)))))

;; Undo the first `count` replacements and clean up, or leave the record for
;; recovery when interrupted.
(define (abort
  [session : (& session-l fx.Session)]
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
  [session : (& session-l fx.Session)]
  [checked : (& checked-l core.Plan)]
  [journal : (& journal-l core.Record)]) : core.Outcome
  (let
    [dests (dest_vec.view (& checked.dests))]
    [entries (entry_vec.view (& journal.entries))]
    [coord : String (core.coordinator checked)]
    (for [p (iterator.range 0 (length dests))]
      (match (replace-one
        session
        (& (array-ref dests p))
        (& (array-ref entries p))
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
  [session : (& session-l fx.Session)]
  [checked : (& checked-l core.Plan)]) : core.Step
  (let
    [dirs (string_vec.view (& checked.dirs))]
    (for [i (iterator.range 0 (length dirs))]
      (match (fx.read-entry
        session
        (& (array-ref dirs i))
        (& core.pointer-name)
        0)
        [(Missing) unit]
        [_
          (return (Err (RecoveryRequired (core.shown (& (array-ref dirs i))))))])))
  (Ok))

(define (preflight
  [root : (& str)]
  [checked : (& checked-l core.Plan)]
  [candidates : (& candidates-l candidate_vec.Vec)]) : core.Outcome
  (with
    ([session
        (fx.new-session core.no-faults core.never-cancelled 0)
        fx.cleanup-session])
    (settle (open-plan! (&mut session) root checked false))
    (match (admit (&mut session) checked candidates)
      [(Err outcome) outcome]
      [(Ok) Ready])))

(define (commit
  [root : (& str)]
  [checked : (& checked-l core.Plan)]
  [candidates : (& candidates-l candidate_vec.Vec)]
  [fault : (-> i64 i64 core.Fault)]
  [cancel : (-> bool)]
  [deadline-ms : i64]) : core.Outcome
  (with
    ([held (fx.new-session fault cancel deadline-ms) fx.cleanup-session])
    (let
      [done : core.Outcome (commit-held (&mut held) root checked candidates)]
      (fx.release! (&mut held))
      done)))

(define (commit-held
  [session : (&mut session-l fx.Session)]
  [root : (& str)]
  [checked : (& checked-l core.Plan)]
  [candidates : (& candidates-l candidate_vec.Vec)]) : core.Outcome
  (let
    [tx : String (new-tx)]
    (settle (open-plan! session root checked true))
    (settle (check-idle session checked))
    (settle (admit session checked candidates))
    (when
      (= (string.string-length (& tx)) 0)
      (return (RolledBack "transaction id unavailable")))
    (let
      [journal : core.Record (build-journal checked candidates tx)]
      (match (prepare session checked candidates (& journal))
        [(Err (Interrupted)) Interrupted]
        [(Err outcome) (finish session checked (& journal.tx) outcome)]
        [(Ok) (cutover session checked (& journal))]))))

;; Without a journal, drop the orphans of `pointer` (in `path`) and of the
;; same transaction in its coordinator, which may name no destination of the
;; caller; other directories' orphans resolve when they are recovered.
(define (clean-orphans
  [session : (& session-l fx.Session)]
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
  [session : (& session-l fx.Session)]
  [path : (& str)]
  [pointer : (& pointer-l core.Record)]) : core.Outcome
  (let
    [owned (entry_vec.view (& pointer.entries))]
    (for [i (iterator.range 0 (length owned))]
      (let
        [p : i64 (array-ref owned i).index]
        (unless
          (and
            (fx.unlink-entry
              session
              path
              (& (core.owned-name (& pointer.tx) p ".new")))
            (fx.unlink-entry
              session
              path
              (& (core.owned-name (& pointer.tx) p ".old"))))
          (return (CleanupFailed (core.shown path))))))
    (if (and
      (fx.unlink-entry session path (& core.pointer-name))
      (s-flush session path))
      Recovered
      (CleanupFailed (core.shown path)))))

(define (read-pointer [session : (& session-l fx.Session)] [path : (& str)]) : core.RecordResult
  (match (fx.read-entry
    session
    path
    (& core.pointer-name)
    core.max-record-bytes)
    [(Found text) (core.decode (& text) (& core.pointer-header))]
    [(Missing) (Err "")]
    [(Unreadable) (Err "pointer")]))

;; Levels from directory `dir` (opened as given) up to the coordinator its
;; pointer names; -1 without a pointer or an openable directory, 0 when the
;; pointer is unreadable so that `recover` reports it. Unguarded: it only
;; locates the root that `recover` then resolves under the guards.
(define (pending-levels [dir : (& str)]) : i64
  (match (fx.read-entry-unguarded
    dir
    (& core.pointer-name)
    core.max-record-bytes)
    [(Found text)
      (match (core.decode (& text) (& core.pointer-header))
        [(Ok pointer) pointer.value]
        [(Err _) 0])]
    [(Missing) -1]
    [(Unreadable) 0]))

(define (recover
  [root : (& str)]
  [path : (& str)]
  [fault : (-> i64 i64 core.Fault)]
  [cancel : (-> bool)]
  [deadline-ms : i64]) : core.Outcome
  (with
    ([held (fx.new-session fault cancel deadline-ms) fx.cleanup-session])
    (let
      [done : core.Outcome (recover-held (&mut held) root path)]
      (fx.release! (&mut held))
      done)))

(define (recover-held
  [session : (&mut session-l fx.Session)]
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
        (fx.unlink-entry session (& coord) (& core.journal-next-name))
        (return required))
      (let
        [journal : core.Record
          (match (fx.read-entry
            session
            (& coord)
            (& core.journal-name)
            core.max-record-bytes)
            [(Missing)
              (return (clean-orphans session path (& coord) (& pointer)))]
            [(Unreadable) (return required)]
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