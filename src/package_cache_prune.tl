;; Explicit, recoverable pruning of unreferenced package cache entries.
;;
;; Lock order: package-lock writer guard (held by the caller), then the cache
;; namespace guard `<root>/prune.lock`, then a slot's `<entry>.lock`, then a
;; non-blocking exclusive try on its `<entry>.lease`. Readers pin the lease
;; shared before they look an entry up, so a busy lease means a live consumer.
;; A pruned entry is renamed in place to `<slot>.pruned.<token>`. Its journal
;; `<root>/prune/<token>/record` is written before every move and names only
;; the slot and the token. Lease files are never deleted.
(import package_cache_core as cache)
(import package_cache_transaction as cache_tx)
(import stdlib.byte_buf)
(import stdlib.fs)
(import stdlib.fs_rooted as rooted)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.sort)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.string)
(import stdlib.vector)
(import (sort.vec String) as name_sort)
(import (vector.vector String) as names)

;; Fault points for tests. A true return stops at that point as if killed.
(defenum Step
  (Intent)
  (Move)
  (Marked)
  (Restore)
  (Purge))

(define (never-fails [_step : Step]) : bool
  false)

(defstruct Report
  (text String)
  (ok bool))

(define record-version : String
  "typelisp-prune-v1")
(define journal-component : String
  "prune")
(define pruned-infix : String
  ".pruned.")

(define (guard-path [root : (& str)]) : String
  (fs.path-join root "prune.lock"))

(define (journal-path [root : (& str)]) : String
  (fs.path-join root (& journal-component)))

(define (generation-name [slot : (& str)] [token : (& str)]) : String
  (str_cat.str-cat-scoped
    (string.copy slot)
    (string.copy (& pruned-infix))
    (string.copy token)))

;; Tokens are `<pid>-<attempt>`: two bounded decimal runs.
(define (token? [token : (& str)]) : bool
  (let
    [length : i64 (string.string-length token)]
    [dash : i64 -1]
    (unless (and (>= length 3) (<= length 41)) (return false))
    (for [i (iterator.range 0 length)]
      (let
        [letter : char (string.char-at token i)]
        (cond
          [(and (>= letter '0') (<= letter '9')) unit]
          [(and (= letter '-') (< dash 0)) (set! dash i)]
          [else (return false)])))
    (and (> dash 0) (< dash (- length 1)))))

;; A pruned generation name: a slot, the infix and a token.
(define (generation-name? [name : (& str)]) : bool
  (let
    [length : i64 (string.string-length name)]
    [infix : i64 (string.string-length (& pruned-infix))]
    (and
      (> length (+ 64 infix))
      (cache.package-cache-slot-component? (string.substring-view name 0 64))
      (string.is-string-prefix-at name (& pruned-infix) 64)
      (token? (string.substring-view name (+ 64 infix) (- length (+ 64 infix)))))))

(defstruct Record
  (state String)
  (slot String))

(defenum ResultRecord
  (:must-use)
  (Ok Record)
  (Missing)
  (Err String))

(define (record-text [state : (& str)] [slot : (& str)] [token : (& str)]) : String
  (str_cat.str-cat
    (string.copy (& record-version))
    "\nstate="
    (string.copy state)
    "\nslot="
    (string.copy slot)
    "\ntoken="
    (string.copy token)
    "\n"))

(define (record-file [root : (& str)] [token : (& str)]) : String
  (fs.path-join (& (fs.path-join (& (journal-path root)) token)) "record"))

(define (read-record [root : (& str)] [token : (& str)]) : ResultRecord
  (let
    [path : String (record-file root token)]
    (match (fs.try-file-kind-no-follow (& path))
      [(OkFsFileKind kind)
        (unless
          (fs.file-kind-regular? kind)
          (return (Err "prune record is not a regular file")))]
      [(ErrFsFileKind (IoNotFound _)) (return Missing)]
      [(ErrFsFileKind error) (return (Err (io.error-message error)))])
    (match (io.try-read-file (& path))
      [(ErrIoBytes error) (Err (io.error-message error))]
      [(OkIoBytes bytes)
        (let
          [text : String (byte_buf.to-string bytes)]
          [prefix : String
            (str_cat.str-cat (string.copy (& record-version)) "\nstate=")]
          [start : i64 (string.string-length (& prefix))]
          [end : i64 (string.index-of-byte (& text) start (cast '\n' : u8))]
          (unless
            (and
              (string.is-string-prefix-at (& text) (& prefix) 0)
              (> end start))
            (return (Err "malformed prune record")))
          (let
            [state : String (string.substring (& text) start (- end start))]
            [slot-start : i64 (+ end (string.string-length "\nslot="))]
            [slot : String
              (if (< (+ slot-start 64) (string.string-length (& text)))
                (string.substring (& text) slot-start 64)
                "")]
            [expected : String (record-text (& state) (& slot) token)]
            (if (and
              (or
                (string.eq (& state) "intent")
                (string.eq (& state) "quarantined")
                (string.eq (& state) "purging"))
              (cache.package-cache-slot-component? (& slot))
              (string.eq (& text) (& expected)))
              (Ok (Record state slot))
              (Err "malformed prune record"))))])))

;; Replace the record atomically so a reader sees the old or the new state.
;; The temporary is flushed to storage before it replaces the record.
(define (write-record!
  [root : (& str)]
  [token : (& str)]
  [state : (& str)]
  [slot : (& str)]) : String
  (let
    [path : String (record-file root token)]
    [temporary : String (str_cat.str-cat-scoped (string.copy (& path)) ".tmp")]
    [text : String (record-text state slot token)]
    [handle : io.FileHandle
      (match (io.file-open (& temporary) OpenWriteTruncate)
        [(OkIoFile handle) handle]
        [(ErrIoFile error)
          (return
            (str_cat.str-cat-scoped
              "write prune record: "
              (io.error-message error)))])]
    [written : io.ResultIoUnit
      (match (io.file-write (& handle) (byte_buf.str-as-bytes (& text)))
        [(OkIoUnit) (io.file-flush (& handle))]
        [(ErrIoUnit error) (ErrIoUnit error)])]
    [closed : io.ResultIoUnit (io.file-close handle)]
    (for [result (array written closed)]
      (match result
        [(OkIoUnit) unit]
        [(ErrIoUnit error)
          (return
            (str_cat.str-cat-scoped
              "write prune record: "
              (io.error-message error)))]))
    (match (fs.try-atomic-replace (& temporary) (& path))
      [(OkIoUnit) ""]
      [(ErrIoUnit error)
        (str_cat.str-cat-scoped "write prune record: " (io.error-message error))])))

;; Remove only the two names this module creates, then the empty directory.
(define (forget-record! [root : (& str)] [token : (& str)]) : String
  (let
    [directory : String (fs.path-join (& (journal-path root)) token)]
    [path : String (record-file root token)]
    [temporary : String (str_cat.str-cat-scoped (string.copy (& path)) ".tmp")]
    (for [name (array path temporary)]
      (match (fs.try-remove-file (& name))
        [(or (OkIoUnit) (ErrIoUnit (IoNotFound _))) unit]
        [(ErrIoUnit error)
          (return
            (str_cat.str-cat-scoped
              "remove prune record: "
              (io.error-message error)))]))
    (match (fs.try-remove-dir (& directory))
      [(OkIoUnit) ""]
      [(ErrIoUnit error)
        (str_cat.str-cat-scoped
          "remove prune record: "
          (io.error-message error))])))

(define (status-error [action : (& str)] [status : rooted.Status]) : String
  (cache_tx.status-error action status))

;; Claim `<root>/prune/<pid>-<n>` by exclusive creation. `next` carries `n`
;; across one run, so a run may claim any number of tokens.
(define (claim-token [journal : (& rooted.Directory)] [next : (&mut i64)]) : String
  (while true
    (let
      [token : String
        (str_cat.str-cat-scoped
          (string.int->string (fs.process-id))
          "-"
          (string.int->string (deref next)))]
      [_ (set! (deref next) (+ (deref next) 1))]
      [dir : rooted.Directory
        (rooted.create-directory journal (& token) rooted.never-cancelled)]
      [status : rooted.Status (rooted.directory-status (& dir))]
      (rooted.drop-directory dir)
      (match status.operation
        [(Ok) (return token)]
        [(AlreadyExists) unit]
        [_ (return "")])))
  "")

(define (open-journal [root : (& rooted.Directory)]) : rooted.Directory
  (cache_tx.open-parent root (& journal-component)))

(defenum Presence
  (Present)
  (Absent)
  (Unknown String))

(define (directory-presence [path : (& str)]) : Presence
  (match (fs.try-file-kind-no-follow path)
    [(OkFsFileKind kind)
      (if (fs.file-kind-directory? kind)
        Present
        (Unknown "pruned generation is not a physical directory"))]
    [(ErrFsFileKind (IoNotFound _)) Absent]
    [(ErrFsFileKind error) (Unknown (io.error-message error))]))

(define (remove-generation! [git : (& rooted.Directory)] [name : (& str)]) : String
  (let
    [removed : rooted.Status (rooted.remove-entry-tree! git name)]
    (match removed.operation
      [(NotFound) ""]
      [_ (status-error "purge pruned generation" removed)])))

(define (line [kind : (& str)] [subject : (& str)] [detail : (& str)]) : String
  (str_cat.str-cat
    (string.copy kind)
    " "
    (string.copy subject)
    " "
    (string.copy detail)
    "\n"))

(define (failed [problem : (& str)]) : Report
  (Report (line "error" "-" problem) false))

(define (join [first : Report] [second : Report]) : Report
  (Report (str_cat.str-cat first.text second.text) (and first.ok second.ok)))

;; Finish one journal entry. "" means it is coherent.
(define (recover-token!
  [root : (& str)]
  [git-path : (& str)]
  [git : (& rooted.Directory)]
  [token : (& str)]) : String
  (match (read-record root token)
    [(Missing) (forget-record! root token)]
    [(Err message) message]
    [(Ok record)
      (let
        [name : String (generation-name (& record.slot) token)]
        [presence : Presence
          (directory-presence (& (fs.path-join git-path (& name))))]
        (cond
          [(string.eq (& record.state) "quarantined")
            (match presence
              [(Present) ""]
              ;; A restore moved the generation back to its slot and stopped
              ;; before it forgot the record; the live slot owns it now.
              [(Absent) (forget-record! root token)]
              [(Unknown message) message])]
          [(string.eq (& record.state) "intent")
            (match presence
              [(Present)
                (write-record! root token "quarantined" (& record.slot))]
              ;; The move never happened, so the live slot is untouched.
              [(Absent) (forget-record! root token)]
              [(Unknown message) message])]
          [else
            (match presence
              [(Unknown message) message]
              [_
                (let
                  [removed : String (remove-generation! git (& name))]
                  (if (string.eq (& removed) "")
                    (forget-record! root token)
                    removed))])]))]))

;; Bring every journal entry to a coherent state. The caller holds the
;; namespace guard, so the previous holder has finished or exited. Records
;; are the only proof of ownership; nothing is judged by age.
(define (recover!
  [root : (& str)]
  [git-path : (& str)]
  [git : (& rooted.Directory)]) : Report
  (match (fs.try-read-dir (& (journal-path root)))
    [(ErrIoStringVector (IoNotFound _)) (Report "" true)]
    [(ErrIoStringVector error)
      (failed (& (str_cat.str-cat "recover: " (io.error-message error))))]
    [(OkIoStringVector entries)
      (let
        [sorted : fs.FsStringVector entries]
        [report : Report (Report "" true)]
        (name_sort.sort! (&mut sorted.items) sort.string-less?)
        (for [token (& sorted.items)]
          (when
            (token? token)
            (let
              [problem : String (recover-token! root git-path git token)]
              (unless
                (string.eq (& problem) "")
                (set!
                  report
                  (join
                    report
                    (failed
                      (&
                        (str_cat.str-cat
                          "recover "
                          (string.copy token)
                          ": "
                          problem)))))))))
        report)]))

;; Slots present in the cache that no declared lock row references, sorted.
(define (candidates [git : (& str)] [referenced : (& names.Vec)]) : names.Vec
  (let
    [out : names.Vec (names.new)]
    (match (fs.try-read-dir git)
      [(ErrIoStringVector _) out]
      [(OkIoStringVector entries)
        (let
          [sorted : fs.FsStringVector entries]
          (name_sort.sort! (&mut sorted.items) sort.string-less?)
          (for [name (& sorted.items)]
            (when
              (and
                (cache.package-cache-slot-component? name)
                (not (names.contains? referenced name)))
              (names.push-ref! (&mut out) (string.copy name))))
          out)])))

;; Dry run: read-only and deterministic.
(define (plan [git : (& str)] [referenced : (& names.Vec)]) : Report
  (let
    [text : String ""]
    [found : names.Vec (candidates git referenced)]
    (for [slot (names.view (& found))]
      (set! text (str_cat.str-cat text (line "candidate" slot "unreferenced"))))
    (Report text true)))

(defenum Outcome
  (:must-use)
  (Pruned String)
  (Skipped String)
  (Failed String))

(define (release-lock [lock : fs.FsFileLock] [action : (& str)]) : String
  (match (fs.file-lock-release lock)
    [(OkIoUnit) ""]
    [(ErrIoUnit error)
      (str_cat.str-cat-scoped (string.copy action) (io.error-message error))]))

;; Under the slot lock and an exclusive lease, recheck and move one entry.
(define (prune-leased!
  [root : (& str)]
  [git-path : (& str)]
  [git : (& rooted.Directory)]
  [journal : (& rooted.Directory)]
  [slot : (& str)]
  [referenced : (& names.Vec)]
  [next : (&mut i64)]
  [fault : (-> Step bool)]) : Outcome
  (when (names.contains? referenced slot) (return (Skipped "referenced")))
  (match (directory-presence (& (fs.path-join git-path slot)))
    [(Present) unit]
    [_ (return (Skipped "changed"))])
  (let
    [token : String (claim-token journal next)]
    (when (string.eq (& token) "") (return (Failed "cannot claim prune token")))
    (let
      [intent : String (write-record! root (& token) "intent" slot)]
      (unless (string.eq (& intent) "") (return (Failed intent)))
      (when (fault Intent) (return (Failed "interrupted after intent")))
      (let
        [moved : rooted.Mutation
          (rooted.quarantine-entry
            git
            slot
            (& (generation-name slot (& token))))]
        [move-error : String
          (cache_tx.mutation-error "prune cache entry" moved)]
        (unless
          (string.eq (& move-error) "")
          (return
            (Failed
              (cache_tx.join-errors
                (& move-error)
                (& (forget-record! root (& token)))))))
        (when (fault Move) (return (Failed "interrupted after move")))
        (let
          [recorded : String (write-record! root (& token) "quarantined" slot)]
          (unless (string.eq (& recorded) "") (return (Failed recorded)))
          (when (fault Marked) (return (Failed "interrupted after record")))
          (Pruned token))))))

(define (prune-slot!
  [root : (& str)]
  [git-path : (& str)]
  [git : (& rooted.Directory)]
  [journal : (& rooted.Directory)]
  [slot : (& str)]
  [referenced : (& names.Vec)]
  [next : (&mut i64)]
  [fault : (-> Step bool)]) : Outcome
  (let
    [entry : String (fs.path-join git-path slot)]
    [guard : String (str_cat.str-cat-scoped (string.copy (& entry)) ".lock")]
    [lease : String (cache.package-cache-lease-path (& entry))]
    [problem : String
      (cache_tx.join-errors
        (& (cache.package-cache-guard-path-error (& guard)))
        (& (cache.package-cache-guard-path-error (& lease))))]
    (unless (string.eq (& problem) "") (return (Failed problem)))
    (let
      [slot-lock : fs.FsFileLock
        (match (fs.file-lock-acquire (& guard))
          [(OkFsFileLock lock) lock]
          [(ErrFsFileLock error)
            (return
              (Failed
                (str_cat.str-cat-scoped
                  "lock cache entry: "
                  (io.error-message error))))])]
      ;; Never wait for a reader: a held lease means a live consumer.
      [outcome : Outcome
        (match (fs.file-lock-try-acquire (& lease))
          [(BusyFsFileTryLock) (Skipped "in-use")]
          [(ErrFsFileTryLock error)
            (Failed
              (str_cat.str-cat-scoped
                "lease cache entry: "
                (io.error-message error)))]
          [(LockedFsFileTryLock held)
            (let
              [result : Outcome
                (prune-leased!
                  root
                  git-path
                  git
                  journal
                  slot
                  referenced
                  next
                  fault)]
              [released : String (release-lock held "unlease cache entry: ")]
              (if (string.eq (& released) "")
                result
                (Failed released)))])]
      [unlocked : String (release-lock slot-lock "unlock cache entry: ")]
      (if (string.eq (& unlocked) "")
        outcome
        (Failed unlocked)))))

(defenum Operation
  (Apply names.Vec)
  (Restore String)
  (Purge String))

(define (apply-under-guard
  [root : (& str)]
  [git-path : (& str)]
  [git : (& rooted.Directory)]
  [journal : (& rooted.Directory)]
  [referenced : (& names.Vec)]
  [fault : (-> Step bool)]) : Report
  (let
    [report : Report (Report "" true)]
    [found : names.Vec (candidates git-path referenced)]
    [next : i64 1]
    (for [slot (names.view (& found))]
      (set!
        report
        (join
          report
          (match (prune-slot!
            root
            git-path
            git
            journal
            slot
            referenced
            (&mut next)
            fault)
            [(Pruned token) (Report (line "pruned" slot (& token)) true)]
            [(Skipped reason) (Report (line "skipped" slot (& reason)) true)]
            [(Failed reason) (Report (line "error" slot (& reason)) false)]))))
    report))

(defenum ResultRecordReport
  (:must-use)
  (Ok Record)
  (Err Report))

(define (quarantined-record [root : (& str)] [token : (& str)]) : ResultRecordReport
  (unless (token? token) (return (Err (failed "invalid prune token"))))
  (match (read-record root token)
    [(Ok record)
      (if (string.eq (& record.state) "quarantined")
        (Ok record)
        (Err (failed "prune record is not quarantined")))]
    [(Missing) (Err (failed "unknown prune token"))]
    [(Err message) (Err (failed (& message)))]))

;; The generation must still verify against its own metadata and slot.
(define (verify-generation [path : (& str)] [slot : (& str)]) : String
  (match (cache.package-cache-observed-key path slot)
    [(Err message) (str_cat.str-cat-scoped "source/key mismatch: " message)]
    [(Ok key)
      (match (cache.package-cache-verify-entry path (& key))
        [(Ok _) ""]
        [(Err failure)
          (str_cat.str-cat-scoped "source/key mismatch: " failure.reason)])]))

(define (restore-under-guard
  [root : (& str)]
  [git-path : (& str)]
  [git : (& rooted.Directory)]
  [token : (& str)]
  [fault : (-> Step bool)]) : Report
  (let
    [record : Record
      (match (quarantined-record root token)
        [(Ok record) record]
        [(Err report) (return report)])]
    [name : String (generation-name (& record.slot) token)]
    [path : String (fs.path-join git-path (& name))]
    [problem : String
      (match (directory-presence (& path))
        [(Present) (verify-generation (& path) (& record.slot))]
        [(Absent) "pruned generation is missing"]
        [(Unknown message) message])]
    (unless (string.eq (& problem) "") (return (failed (& problem))))
    (when (fault Restore) (return (failed "interrupted before restore")))
    (let
      [guard : String
        (str_cat.str-cat-scoped (fs.path-join git-path (& record.slot)) ".lock")]
      [slot-lock : fs.FsFileLock
        (match (fs.file-lock-acquire (& guard))
          [(OkFsFileLock lock) lock]
          [(ErrFsFileLock error)
            (return
              (failed
                (&
                  (str_cat.str-cat
                    "lock cache entry: "
                    (io.error-message error)))))])]
      ;; No-replace rename: an occupied slot is never overwritten.
      [moved : rooted.Mutation
        (rooted.quarantine-entry git (& name) (& record.slot))]
      [unlocked : String (release-lock slot-lock "unlock cache entry: ")]
      [failure : String
        (match moved.operation
          [(AlreadyExists) "destination occupied"]
          [_ (cache_tx.mutation-error "restore cache entry" moved)])]
      [forgotten : String
        (if (string.eq (& failure) "")
          (forget-record! root token)
          "")]
      [problem : String
        (cache_tx.join-errors
          (& failure)
          (& (cache_tx.join-errors (& unlocked) (& forgotten))))]
      (if (string.eq (& problem) "")
        (Report (line "restored" (& record.slot) token) true)
        (failed (& problem))))))

;; Destroy one recorded generation. Only the recorded owned tree is removed;
;; the slot's lock and lease files stay.
(define (purge-under-guard
  [root : (& str)]
  [git : (& rooted.Directory)]
  [token : (& str)]
  [fault : (-> Step bool)]) : Report
  (let
    [record : Record
      (match (quarantined-record root token)
        [(Ok record) record]
        [(Err report) (return report)])]
    [intent : String (write-record! root token "purging" (& record.slot))]
    (unless (string.eq (& intent) "") (return (failed (& intent))))
    (when (fault Purge) (return (failed "interrupted before purge")))
    (let
      [removed : String
        (remove-generation! git (& (generation-name (& record.slot) token)))]
      [problem : String
        (if (string.eq (& removed) "")
          (forget-record! root token)
          removed)]
      (if (string.eq (& problem) "")
        (Report (line "purged" (& record.slot) token) true)
        (failed (& problem))))))

(define (run-under-guard
  [root : (& str)]
  [git-path : (& str)]
  [git : (& rooted.Directory)]
  [journal : (& rooted.Directory)]
  [operation : (& Operation)]
  [fault : (-> Step bool)]) : Report
  (match operation
    [(Apply referenced)
      (apply-under-guard root git-path git journal referenced fault)]
    [(Restore token) (restore-under-guard root git-path git token fault)]
    [(Purge token) (purge-under-guard root git token fault)]))

(define (open-status [dir : (& rooted.Directory)]) : String
  (let
    [status : rooted.Status (rooted.directory-status dir)]
    (match status.operation
      [(Ok) ""]
      [_ (status-error "open package cache" status)])))

;; Open the cache, take the namespace guard, recover, then run `operation`.
;; Apply recomputes candidates here, so a stale dry-run plan authorizes
;; nothing. For apply, the caller holds the package-lock writer guard and
;; passes references from its reread of every declared lock row.
(define (run [root : (& str)] [operation : Operation] [fault : (-> Step bool)]) : Report
  (let
    [git-path : String (cache.package-cache-git-dir root)]
    [guard : String (guard-path root)]
    [problem : String (cache.package-cache-guard-path-error (& guard))]
    (unless (string.eq (& problem) "") (return (failed (& problem))))
    (with
      ([cache-root
          (rooted.open-root root rooted.never-cancelled)
          rooted.drop-directory])
      (let
        [opened : String (open-status (& cache-root))]
        (unless (string.eq (& opened) "") (return (failed (& opened)))))
      (with
        ([git
            (rooted.reopen-directory
              (& cache-root)
              (& cache.package-cache-git-component))
            rooted.drop-directory])
        (let
          [opened : String (open-status (& git))]
          (unless (string.eq (& opened) "") (return (failed (& opened)))))
        (with
          ([journal (open-journal (& cache-root)) rooted.drop-directory])
          (let
            [opened : String (open-status (& journal))]
            (unless (string.eq (& opened) "") (return (failed (& opened)))))
          (let
            [lock : fs.FsFileLock
              (match (fs.file-lock-acquire (& guard))
                [(OkFsFileLock lock) lock]
                [(ErrFsFileLock error)
                  (return
                    (failed
                      (&
                        (str_cat.str-cat
                          "lock cache namespace: "
                          (io.error-message error)))))])]
            [recovered : Report (recover! root (& git-path) (& git))]
            [report : Report
              (if recovered.ok
                (join
                  recovered
                  (run-under-guard
                    root
                    (& git-path)
                    (& git)
                    (& journal)
                    (& operation)
                    fault))
                recovered)]
            [released : String (release-lock lock "unlock cache namespace: ")]
            (if (string.eq (& released) "")
              report
              (join report (failed (& released))))))))))