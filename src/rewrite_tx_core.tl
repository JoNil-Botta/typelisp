;; rewrite_tx_core.tl - Recoverable multi-file source rewrite transactions.
;;
;; A caller supplies every destination's exact original bytes and its complete
;; replacement. The plan is pure; preflight observes without writing; commit
;; and recover share one guarded, journaled state machine. Destinations are
;; paths below a caller root, and every descendant step goes through retained
;; rooted directories (stdlib.fs_rooted_linux).
;;
;; Records, all inside destination parents:
;; - `.tlrw.lock`: permanent per-directory guard, locked in plan order.
;; - `.tlrw.pending`: this directory's pointer: tx id, levels up to the
;;   coordinator and owned entry indices. Written before any stage.
;; - `.tlrw.<tx>.<i>.new` / `.old`: verified stage and complete backup.
;; - `.tlrw.journal`: coordinator record in the deepest common directory,
;;   carrying the one decision, `restore-old` until every destination is
;;   verified new, then `keep-new`. It is written only after every stage and
;;   backup is verified, and removed first during cleanup, so a pointer
;;   without a journal always means no source needs restoring.
;;
;; Windows: the rooted file-identity, attribute and guard surface (#7560,
;; #7109) does not exist yet. A path-string fallback could neither prove
;; identity nor lock a retained sidecar, so every effectful entry point
;; returns Unsupported there before touching the filesystem.
(import stdlib.byte_buf)
(import stdlib.crypto_sha256 as sha256)
(import stdlib.iterator)
(import stdlib.sort)
(import stdlib.string)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.vector)
(cfg (not windows) (import stdlib.crypto_random as random))
(cfg (not windows) (import stdlib.fs_rooted_linux as lx))
(cfg (not windows) (import stdlib.time))

;; Callers act differently on each outcome; messages name caller paths only.
(defenum Outcome
  (:must-use)
  (Unchanged)
  (Ready)
  (Committed)
  (Recovered)
  (Invalid String)
  (Unsupported String)
  (Stale String)
  (Conflict String)
  (RolledBack String)
  (RecoveryRequired String)
  (CleanupFailed String)
  (Interrupted))

(defenum Step
  (:must-use)
  (Ok)
  (Err Outcome))

;; A fault hook sees (step, index) before each boundary. Crash abandons the
;; transaction as process death would; Fail is a handled I/O failure.
(defenum Fault
  (Continue)
  (Fail)
  (Crash))

(define step-pointer : i64
  1)
(define step-stage : i64
  2)
(define step-backup : i64
  3)
(define step-journal : i64
  4)
(define step-replace : i64
  5)
(define step-replaced : i64
  6)
(define step-decision : i64
  7)
(define step-cleanup : i64
  8)
(define step-restore : i64
  9)

(define (no-faults [_step : i64] [_index : i64]) : Fault
  Continue)

(define (never-cancelled) : bool
  false)

(define max-destinations : i64
  1024)
(define max-path-bytes : i64
  4096)
(define max-record-bytes : i64
  4194304)

(defstruct Candidate
  (path String)
  (original String)
  (replacement String))

(import (vector.vector Candidate core) as candidate_vec)

;; `candidate` indexes the caller's vector: buffers are never copied.
(defstruct Dest
  (candidate i64)
  (parent String)
  (name String))

(import (vector.vector Dest core) as dest_vec)
(import (vector.vector String) as string_vec)
(import (vector.vector i64 core) as index_vec)

(defstruct Plan
  (dests dest_vec.Vec)
  (coordinator i64)
  (dirs string_vec.Vec))

(defenum PlanResult
  (:must-use)
  (Ok Plan)
  (Err Outcome))

(define (join [parent : (& str)] [name : (& str)]) : String
  (if (= (string.string-length parent) 0)
    (string.copy name)
    (str_cat.str-cat parent "/" name)))

(define (component-ok? [text : (& str)] [start : i64] [end : i64]) : bool
  (let
    [len : i64 (- end start)]
    (and
      (> len 0)
      (<= len 255)
      (not (and (= len 1) (= (string.char-at text start) '.')))
      (not
        (and
          (= len 2)
          (= (string.char-at text start) '.')
          (= (string.char-at text (+ start 1)) '.')))
      (not (string.is-string-prefix-at text ".tlrw" start))
      (all? [i (iterator.range start end)]
        (let
          [c : i64 (cast (string.char-at text i) : i64)]
          (and (>= c 32) (!= c 127) (!= c 92)))))))

;; Split `path` at its last '/' after checking every component.
(define (split-path [path : (& str)]) : (Tuple bool i64)
  (let
    [len : i64 (string.string-length path)]
    [start : i64 0]
    [last : i64 -1]
    [ok : bool (and (> len 0) (<= len max-path-bytes))]
    (while (and ok (<= start len))
      (let
        [slash : i64 (string.index-of-byte path start (cast '/' : u8))]
        [end : i64
          (if (< slash 0)
            len
            slash)]
        (set! ok (component-ok? path start end))
        (when (>= slash 0) (set! last slash))
        (set! start (+ end 1))))
    (tuple ok last)))

(define (dest-less? [left : (& Dest)] [right : (& Dest)]) : bool
  (if (string.eq (& left.parent) (& right.parent))
    (sort.string-less-borrowed? (& left.name) (& right.name))
    (sort.string-less-borrowed? (& left.parent) (& right.parent))))

;; Stable insertion sort of an index permutation; plans are bounded by
;; `max-destinations`.
(define (sorted-order [dests : (& dests-l dest_vec.Vec)]) : index_vec.Vec
  (let
    [order : index_vec.Vec (index_vec.new)]
    [view : (& dests-l (Slice Dest)) (dest_vec.view dests)]
    (for [i (iterator.range 0 (length view))]
      (index_vec.push-ref! (&mut order) i))
    (let
      [slots (index_vec.view-mut (&mut order))]
      (for [i (iterator.range 1 (length slots))]
        (let
          [j : i64 i]
          (while (and
            (> j 0)
            (dest-less?
              (& (array-ref view (array-ref slots j)))
              (& (array-ref view (array-ref slots (- j 1))))))
            (let
              [held : i64 (array-ref slots j)]
              (set! (array-ref slots j) (array-ref slots (- j 1)))
              (set! (array-ref slots (- j 1)) held)
              (set! j (- j 1)))))))
    order))

;; Number of '/'-separated components shared by two directory paths.
(define (common-prefix [left : (& str)] [right : (& str)]) : i64
  (let
    [n : i64 (min (string.string-length left) (string.string-length right))]
    [i : i64 0]
    [cut : i64 0]
    (while (and (< i n) (= (string.char-at left i) (string.char-at right i)))
      (when (= (string.char-at left i) '/') (set! cut i))
      (set! i (+ i 1)))
    (if (and
      (= i n)
      (or (= i (string.string-length left)) (= (string.char-at left i) '/'))
      (or (= i (string.string-length right)) (= (string.char-at right i) '/')))
      i
      cut)))

(define (min [a : i64] [b : i64]) : i64
  (if (< a b)
    a
    b))

(define (dir-index [dirs : (& dirs-l string_vec.Vec)] [path : (& str)]) : i64
  (let
    [found : i64 -1]
    [view : (& dirs-l (Slice String)) (string_vec.view dirs)]
    (for [i (iterator.range 0 (length view))]
      (when (string.eq (& (array-ref view i)) path) (set! found i)))
    found))

;; Normalize: validate paths, collapse exact duplicates, reject conflicting
;; duplicates, drop unchanged candidates and order by (parent, name).
(define (plan [candidates : (& candidates-l candidate_vec.Vec)]) : PlanResult
  (let
    [dests : dest_vec.Vec (dest_vec.new)]
    [view : (& candidates-l (Slice Candidate)) (candidate_vec.view candidates)]
    (for [i (iterator.range 0 (length view))]
      (let
        [c (& (array-ref view i))]
        [split (split-path (& c.path))]
        [last : i64 (tuple-ref split 1)]
        [len : i64 (string.string-length (& c.path))]
        (unless
          (tuple-ref split 0)
          (return (Err (Invalid (string.copy (& c.path))))))
        (unless
          (string.eq (& c.original) (& c.replacement))
          (dest_vec.push-ref!
            (&mut dests)
            (Dest
              i
              (if (< last 0)
                ""
                (string.copy (string.substring-view (& c.path) 0 last)))
              (string.copy
                (string.substring-view (& c.path) (+ last 1) (- len (+ last 1)))))))))
    (let
      [unique : dest_vec.Vec (dest_vec.new)]
      [dirs : string_vec.Vec (string_vec.new)]
      [prefix : i64 -1]
      [first-parent : String ""]
      [order : index_vec.Vec (sorted-order (& dests))]
      [ranked (index_vec.view (& order))]
      [all (dest_vec.view (& dests))]
      (for [i (iterator.range 0 (length ranked))]
        (let
          [d (& (array-ref all (array-ref ranked i)))]
          [dup : bool
            (and
              (> i 0)
              (let
                [prev (& (array-ref all (array-ref ranked (- i 1))))]
                (and
                  (string.eq (& prev.parent) (& d.parent))
                  (string.eq (& prev.name) (& d.name))
                  (begin
                    (unless
                      (same-candidate? candidates prev.candidate d.candidate)
                      (return (Err (Invalid (dest-path d)))))
                    true))))]
          (unless
            dup
            (when
              (< (dir-index (& dirs) (& d.parent)) 0)
              (string_vec.push-ref! (&mut dirs) (string.copy (& d.parent))))
            (if (< prefix 0)
              (begin
                (set! first-parent (string.copy (& d.parent)))
                (set! prefix (string.string-length (& d.parent))))
              (set!
                prefix
                (min
                  prefix
                  (common-prefix
                    (string.substring-view (& first-parent) 0 prefix)
                    (& d.parent)))))
            (dest_vec.push-ref!
              (&mut unique)
              (Dest
                d.candidate
                (string.copy (& d.parent))
                (string.copy (& d.name)))))))
      (cond
        [(= (dest_vec.len (& unique)) 0) (Err Unchanged)]
        [(> (dest_vec.len (& unique)) max-destinations)
          (Err (Invalid "too many destinations"))]
        [else
          (let
            [coordinator : String
              (string.copy (string.substring-view (& first-parent) 0 prefix))]
            (when
              (< (dir-index (& dirs) (& coordinator)) 0)
              (string_vec.push-ref! (&mut dirs) (string.copy (& coordinator))))
            (string_sort.sort! (&mut dirs) sort.string-less?)
            (Ok (Plan unique (dir-index (& dirs) (& coordinator)) dirs)))]))))

(import (sort.vec String) as string_sort)

(define (same-candidate?
  [candidates : (& candidates-l candidate_vec.Vec)]
  [a : i64]
  [b : i64]) : bool
  (let
    [view : (& candidates-l (Slice Candidate)) (candidate_vec.view candidates)]
    (and
      (string.eq
        (& (array-ref view a).original)
        (& (array-ref view b).original))
      (string.eq
        (& (array-ref view a).replacement)
        (& (array-ref view b).replacement)))))

;; ---------------------------------------------------------------------------
;; Record codec: versioned, line-based, bounded, SHA-256 sealed.
(define (hex-digest [data : (& bytes)]) : String
  (match (sha256.digest data)
    [(Sha256FinalizeOk digest) (sha256.to-hex (& digest))]
    [(Sha256FinalizeErr _) ""]))

(define (seal [body : String]) : String
  (str_cat.str-cat
    (& body)
    "sum "
    (hex-digest (byte_buf.str-as-bytes (& body)))
    "\n"))

;; The sealed body (without the trailer) or "" when malformed or tampered.
(define (unseal [text : (& str)] [header : (& str)]) : String
  (let
    [len : i64 (string.string-length text)]
    [trailer : i64 (- len 69)]
    (if (and
      (> trailer 0)
      (<= len max-record-bytes)
      (string.is-string-prefix-at text header 0)
      (string.is-string-prefix-at text "sum " trailer)
      (= (string.char-at text (- len 1)) '\n')
      (= (string.char-at text (- trailer 1)) '\n'))
      (let
        [body : String (string.copy (string.substring-view text 0 trailer))]
        (if (string.eq
          (& (hex-digest (byte_buf.str-as-bytes (& body))))
          (string.substring-view text (+ trailer 4) 64))
          body
          ""))
      "")))

(defstruct Entry
  (index i64)
  (old String)
  (new String)
  (path String))

(import (vector.vector Entry core) as entry_vec)

;; One record shape serves the coordinator journal (value 0 = restore-old,
;; 1 = keep-new) and each directory pointer (value = levels up to the
;; coordinator; entries = the destinations owned in that directory).
(defstruct Record
  (tx String)
  (value i64)
  (entries entry_vec.Vec))

(define journal-header : String
  "tlrw-journal-v1\n")
(define pointer-header : String
  "tlrw-pointer-v1\n")

(define (encode [header : (& str)] [record : (& record-l Record)] [value : i64]) : String
  (let
    [text : String
      (str_cat.str-cat
        header
        "tx "
        (& record.tx)
        "\nvalue "
        (string.int->string value)
        "\n")]
    [entries : (& record-l (Slice Entry)) (entry_vec.view (& record.entries))]
    (for [i (iterator.range 0 (length entries))]
      (let
        [e (& (array-ref entries i))]
        (set!
          text
          (str_cat.str-cat
            (& text)
            "dest "
            (string.int->string e.index)
            " "
            (& e.old)
            " "
            (& e.new)
            " "
            (& e.path)
            "\n"))))
    (seal text)))

(defstruct Lines
  (start i64)
  (line String))

(define (next-line! [body : (& str)] [cursor : (&mut Lines)]) : bool
  (let
    [nl : i64 (string.index-of-byte body cursor.start (cast '\n' : u8))]
    (if (< nl 0)
      false
      (begin
        (set!
          cursor.line
          (string.copy
            (string.substring-view body cursor.start (- nl cursor.start))))
        (set! cursor.start (+ nl 1))
        true))))

(define (field [line : (& str)] [key : (& str)]) : String
  (let
    [klen : i64 (string.string-length key)]
    (if (and
      (string.is-string-prefix-at line key 0)
      (> (string.string-length line) (+ klen 1))
      (= (string.char-at line klen) ' '))
      (string.copy
        (string.substring-view
          line
          (+ klen 1)
          (- (string.string-length line) (+ klen 1))))
      "")))

(define (parse-count [text : (& str)]) : i64
  (if (and (> (string.string-length text) 0) (<= (string.string-length text) 6))
    (match (string.parse-i64 text)
      [(OkParseI64 n)
        (if (and (>= n 0) (<= n max-destinations))
          n
          -1)]
      [(ErrParseI64 _) -1])
    -1))

(define (hex-ok? [text : (& str)] [len : i64]) : bool
  (and
    (= (string.string-length text) len)
    (all? [i (iterator.range 0 len)]
      (let
        [c : char (string.char-at text i)]
        (or (and (>= c '0') (<= c '9')) (and (>= c 'a') (<= c 'f')))))))

(defenum RecordResult
  (Ok Record)
  (Err String))

;; Strict parse: sealed, exact header, bounded counts, strictly increasing
;; entry indices, lowercase SHA-256 bindings and checked relative paths.
(define (decode [text : (& str)] [header : (& str)]) : RecordResult
  (let
    [body : String (unseal text header)]
    [cursor : Lines (Lines (string.string-length header) "")]
    [result : Record (Record "" 0 (entry_vec.new))]
    [last : i64 -1]
    (unless
      (and
        (> (string.string-length (& body)) 0)
        (next-line! (& body) (&mut cursor))
        (begin
          (set! result.tx (field (& cursor.line) "tx"))
          (hex-ok? (& result.tx) 32))
        (next-line! (& body) (&mut cursor))
        (begin
          (set! result.value (parse-count (& (field (& cursor.line) "value"))))
          (>= result.value 0)))
      (return (Err "record header")))
    (while (next-line! (& body) (&mut cursor))
      (let
        [rest : String (field (& cursor.line) "dest")]
        [sp : i64 (string.index-of-byte (& rest) 0 (cast ' ' : u8))]
        [n : i64
          (if (> sp 0)
            (parse-count (string.substring-view (& rest) 0 sp))
            -1)]
        [len : i64 (string.string-length (& rest))]
        (unless
          (and (> n last) (> len (+ sp 131)))
          (return (Err "record entry")))
        (let
          [entry : Entry
            (Entry
              n
              (string.copy (string.substring-view (& rest) (+ sp 1) 64))
              (string.copy (string.substring-view (& rest) (+ sp 66) 64))
              (string.copy
                (string.substring-view (& rest) (+ sp 131) (- len (+ sp 131)))))]
          (unless
            (and
              (hex-ok? (& entry.old) 64)
              (hex-ok? (& entry.new) 64)
              (tuple-ref (split-path (& entry.path)) 0))
            (return (Err "record entry")))
          (set! last n)
          (entry_vec.push-ref! (&mut result.entries) entry))))
    (Ok result)))

;; Directory `levels` components above `path`, or "?" when that leaves root.
(define (ancestor [path : (& str)] [levels : i64]) : String
  (let
    [end : i64 (string.string-length path)]
    [left : i64 levels]
    (while (> left 0)
      (when (= end 0) (return "?"))
      (while (and (> end 0) (!= (string.char-at path (- end 1)) '/'))
        (set! end (- end 1)))
      (set! end (max 0 (- end 1)))
      (set! left (- left 1)))
    (string.copy (string.substring-view path 0 end))))

(define (max [a : i64] [b : i64]) : i64
  (if (> a b)
    a
    b))

(define (depth [path : (& str)]) : i64
  (if (= (string.string-length path) 0)
    0
    (+
      1
      (let
        [n : i64 0]
        (for [i (iterator.range 0 (string.string-length path))]
          (when (= (string.char-at path i) '/') (set! n (+ n 1))))
        n))))

(define (relative [path : (& str)] [base : (& str)]) : String
  (let
    [blen : i64 (string.string-length base)]
    (if (= blen 0)
      (string.copy path)
      (string.copy
        (string.substring-view
          path
          (+ blen 1)
          (- (string.string-length path) (+ blen 1)))))))

(define (owned-name [tx : (& str)] [index : i64] [suffix : (& str)]) : String
  (str_cat.str-cat ".tlrw." tx "." (string.int->string index) suffix))

(define guard-name : String
  ".tlrw.lock")
(define pointer-name : String
  ".tlrw.pending")
(define journal-name : String
  ".tlrw.journal")
(define journal-next-name : String
  ".tlrw.journal.next")

;; ---------------------------------------------------------------------------
;; Rooted effects (Linux).
(cfg
  (not windows)
  (import (vector.vector lx.FsLinuxRootedDirectory core) as directory_vec))
(cfg
  (not windows)
  (import (vector.vector lx.FsLinuxRootedGuard core) as guard_vec))
(cfg
  (not windows)
  (import (vector.vector lx.FsLinuxRootedSourceSnapshot core) as snapshot_vec))

(cfg
  (not windows)
  (defstruct Session
    (:cleanup cleanup-session)
    (fault (-> i64 i64 Fault))
    (cancel (-> bool))
    (deadline-ms i64)
    (paths string_vec.Vec)
    (dirs directory_vec.Vec (:owned))
    (guards guard_vec.Vec (:owned))))

(cfg
  (not windows)
  (define (ok? [result : lx.FsLinuxRootedResult]) : bool
    (lx.linux-rooted-result-ok? result)))

(cfg
  (not windows)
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
      [_ "i/o failure"])))

(cfg
  (not windows)
  (define (failure [path : (& str)] [result : lx.FsLinuxRootedResult]) : String
    (str_cat.str-cat path ": " (result-name result))))

;; Open the directory named by `path` from `start` below `parent`.
(cfg
  (not windows)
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
          never-cancelled)]
      (if (or
        (< slash 0)
        (not (ok? (lx.linux-rooted-directory-result (& next)))))
        next
        (with
          ([held next lx.cleanup-linux-rooted-directory])
          (walk (& held) path (+ end 1)))))))

(cfg
  (not windows)
  (define (slot [session : (& session-l Session)] [path : (& str)]) : i64
    (dir-index (& session.paths) path)))

;; Open `path` below `root` once per session; with `guard`, also lock it.
(cfg
  (not windows)
  (define (open-dir!
    [session : (&mut session-l Session)]
    [root : (& str)]
    [path : (& str)]
    [guard : bool]) : Step
    (when (>= (slot session path) 0) (return (Ok)))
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
      [result : lx.FsLinuxRootedResult
        (lx.linux-rooted-directory-result (& dir))]
      (string_vec.push-ref! (&mut session.paths) (string.copy path))
      (directory_vec.push-ref! (&mut session.dirs) dir)
      (cond
        [(not (ok? result)) (Err (Invalid (failure (& (shown path)) result)))]
        [guard (acquire session path)]
        [else (Ok)]))))

(define (shown [path : (& str)]) : String
  (if (= (string.string-length path) 0)
    "."
    (string.copy path)))

;; One nonblocking attempt per slice until the absolute monotonic deadline.
(cfg
  (not windows)
  (define (acquire [session : (&mut session-l Session)] [path : (& str)]) : Step
    (while true
      (let
        [dirs : (& session-l (Slice lx.FsLinuxRootedDirectory))
          (directory_vec.view (& session.dirs))]
        [guard : lx.FsLinuxRootedGuard
          (lx.linux-rooted-guard-acquire
            (& (array-ref dirs (slot session path)))
            (& guard-name)
            session.cancel)]
        [result : lx.FsLinuxRootedResult
          (lx.linux-rooted-guard-result (& guard))]
        [now : i64
          (match (time.monotonic-ms)
            [(OkTimeMs ms) ms]
            [(ErrTimeMs _) session.deadline-ms])]
        (guard_vec.push-ref! (&mut session.guards) guard)
        (when (ok? result) (return (Ok)))
        (unless
          (and
            (match result
              [(LinuxRootedLockConflict) true]
              [_ false])
            (< now session.deadline-ms)
            (not (session.cancel)))
          (return
            (Err
              (match result
                [(LinuxRootedLockConflict)
                  (Conflict (failure (& (shown path)) result))]
                [(LinuxRootedCancelled)
                  (Conflict (failure (& (shown path)) result))]
                [_ (Invalid (failure (& (shown path)) result))]))))
        (match (time.sleep-ms (min 10 (- session.deadline-ms now)))
          [(OkTimeUnit) unit]
          [(ErrTimeUnit _) unit])))
    (Ok)))

;; Read one regular entry with a byte bound; symlinks and specials fail.
(cfg
  (not windows)
  (defenum Read
    (Found String)
    (Missing)
    (Failed lx.FsLinuxRootedResult)))

(cfg
  (not windows)
  (define (read-entry
    [dir : (& lx.FsLinuxRootedDirectory)]
    [name : (& str)]
    [limit : i64]) : Read
    (with
      ([file
          (lx.linux-rooted-reopen-file dir name never-cancelled)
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
                never-cancelled)]
            (unless (ok? chunk.operation) (return (Failed chunk.operation)))
            (set!
              buf
              (byte_buf.append-bytes buf (byte_buf.as-bytes (& chunk.bytes))))
            (when
              (> (byte_buf.len (& buf)) limit)
              (return (Failed LinuxRootedLengthMismatch)))
            (when chunk.eof (break))))
        (Found (byte_buf.to-string buf))))))

;; Exclusively create, write, flush and close one entry, then flush its
;; directory. With `admitted`, the stage copies the source's permissions.
(cfg
  (not windows)
  (define (write-entry
    [dir : (& lx.FsLinuxRootedDirectory)]
    [name : (& str)]
    [data : (& data-l str)]
    [source : (& lx.FsLinuxRootedSourceSnapshot)]
    [admitted : bool]) : lx.FsLinuxRootedResult
    (with
      ([file
          (lx.linux-rooted-create-file dir name never-cancelled)
          lx.cleanup-linux-rooted-file])
      (let
        [created : lx.FsLinuxRootedResult
          (lx.linux-rooted-file-result (& file))]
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
                never-cancelled)
              (lx.linux-rooted-file-finish!
                (&mut file)
                bytes
                (byte_buf.bytes-length bytes)
                LinuxRootedRegularFile
                true
                never-cancelled))]
          (cond
            [(not (ok? finish.operation)) finish.operation]
            [(not (ok? finish.close)) finish.close]
            [else (lx.linux-rooted-directory-flush dir never-cancelled)]))))))

;; Session operations name a directory by its root-relative path.
(cfg
  (not windows)
  (define (s-read
    [session : (& session-l Session)]
    [path : (& str)]
    [name : (& str)]
    [limit : i64]) : Read
    (let
      [dirs : (& session-l (Slice lx.FsLinuxRootedDirectory))
        (directory_vec.view (& session.dirs))]
      (read-entry (& (array-ref dirs (slot session path))) name limit))))

(cfg
  (not windows)
  (define (s-digest
    [session : (& session-l Session)]
    [path : (& str)]
    [name : (& str)]) : String
    (match (s-read session path name max-record-bytes)
      [(Found text) (hex-digest (byte_buf.str-as-bytes (& text)))]
      [(Missing) "missing"]
      [(Failed _) "unreadable"])))

(cfg
  (not windows)
  (define (s-write
    [session : (& session-l Session)]
    [path : (& str)]
    [name : (& str)]
    [data : (& str)]
    [source : (& lx.FsLinuxRootedSourceSnapshot)]
    [admitted : bool]) : lx.FsLinuxRootedResult
    (let
      [dirs : (& session-l (Slice lx.FsLinuxRootedDirectory))
        (directory_vec.view (& session.dirs))]
      (write-entry
        (& (array-ref dirs (slot session path)))
        name
        data
        source
        admitted))))

(cfg
  (not windows)
  (define (s-unlink
    [session : (& session-l Session)]
    [path : (& str)]
    [name : (& str)]) : bool
    (let
      [dirs : (& session-l (Slice lx.FsLinuxRootedDirectory))
        (directory_vec.view (& session.dirs))]
      (match (lx.linux-rooted-unlink-entry
        (& (array-ref dirs (slot session path)))
        name
        never-cancelled)
        [(LinuxRootedOk) true]
        [(LinuxRootedNotFound) true]
        [_ false]))))

(cfg
  (not windows)
  (define (s-flush [session : (& session-l Session)] [path : (& str)]) : bool
    (let
      [dirs : (& session-l (Slice lx.FsLinuxRootedDirectory))
        (directory_vec.view (& session.dirs))]
      (ok?
        (lx.linux-rooted-directory-flush
          (& (array-ref dirs (slot session path)))
          never-cancelled)))))

;; Rename within one directory, then flush it.
(cfg
  (not windows)
  (define (s-rename
    [session : (& session-l Session)]
    [path : (& str)]
    [from : (& str)]
    [to : (& str)]
    [replace : bool]) : lx.FsLinuxRootedResult
    (let
      [dirs : (& session-l (Slice lx.FsLinuxRootedDirectory))
        (directory_vec.view (& session.dirs))]
      [dir (& (array-ref dirs (slot session path)))]
      [result : lx.FsLinuxRootedResult
        (if replace
          (lx.linux-rooted-rename-replace dir from dir to never-cancelled)
          (lx.linux-rooted-rename-no-replace dir from dir to never-cancelled))]
      (if (ok? result)
        (lx.linux-rooted-directory-flush dir never-cancelled)
        result))))

(cfg
  (not windows)
  (define (s-snapshot
    [session : (& session-l Session)]
    [path : (& str)]
    [name : (& str)]) : lx.FsLinuxRootedSourceSnapshot
    (let
      [dirs : (& session-l (Slice lx.FsLinuxRootedDirectory))
        (directory_vec.view (& session.dirs))]
      (with
        ([file
            (lx.linux-rooted-reopen-file
              (& (array-ref dirs (slot session path)))
              name
              session.cancel)
            lx.cleanup-linux-rooted-read-file])
        (lx.linux-rooted-read-file-source-snapshot (& file) session.cancel)))))

;; Write a record as `.next`, then rename it into place.
(cfg
  (not windows)
  (define (publish-record
    [session : (& session-l Session)]
    [path : (& str)]
    [text : (& str)]
    [replace : bool]) : bool
    (let
      [none : lx.FsLinuxRootedSourceSnapshot
        (lx.linux-rooted-failed-source-snapshot LinuxRootedClosed)]
      (and
        (s-unlink session path (& journal-next-name))
        (ok? (s-write session path (& journal-next-name) text (& none) false))
        (ok?
          (s-rename session path (& journal-next-name) (& journal-name) replace))))))

(define (coordinator [checked : (& checked-l Plan)]) : String
  (let
    [view : (& checked-l (Slice String)) (string_vec.view (& checked.dirs))]
    (string.copy (& (array-ref view checked.coordinator)))))

(define (dest-path [d : (& Dest)]) : String
  (join (& d.parent) (& d.name)))

;; Rooted admission: regular, single-link, owned, plain-mode, unaliased and
;; byte-identical to the caller's original.
(cfg
  (not windows)
  (define (admit
    [session : (& session-l Session)]
    [checked : (& checked-l Plan)]
    [candidates : (& candidates-l candidate_vec.Vec)]
    [snapshots : (&mut snapshots-l snapshot_vec.Vec)]) : Step
    (let
      [dests : (& checked-l (Slice Dest)) (dest_vec.view (& checked.dests))]
      [inputs : (& candidates-l (Slice Candidate))
        (candidate_vec.view candidates)]
      (for [p (iterator.range 0 (length dests))]
        (let
          [d (& (array-ref dests p))]
          [path : String (dest-path d)]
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
            [prior : (& snapshots-l (Slice lx.FsLinuxRootedSourceSnapshot))
              (snapshot_vec.view snapshots)]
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
                (hex-digest
                  (byte_buf.str-as-bytes
                    (& (array-ref inputs d.candidate).original)))))
            (return (Err (Stale path))))
          (snapshot_vec.push-ref! snapshots snapshot))))
    (Ok)))

(cfg
  (not windows)
  (define (new-session
    [fault : (-> i64 i64 Fault)]
    [cancel : (-> bool)]
    [deadline-ms : i64]) : Session
    (Session
      fault
      cancel
      deadline-ms
      (string_vec.new)
      (directory_vec.new)
      (guard_vec.new))))

(cfg
  (not windows)
  (define (new-tx) : String
    (let
      [buf : byte_buf.ByteBuf
        (byte_buf.append-bytes
          (byte_buf.new)
          (byte_buf.str-as-bytes "0123456789abcdef"))]
      (match (random.fill-random! (byte_buf.as-mut-bytes (&mut buf)))
        [(OkFillRandom)
          (let
            [hex : String (hex-digest (byte_buf.as-bytes (& buf)))]
            (string.copy (string.substring-view (& hex) 0 32)))]
        [(ErrFillRandom _) ""]))))

;; Open (and with `guard`, lock) every planned directory.
(cfg
  (not windows)
  (define (open-plan!
    [session : (&mut session-l Session)]
    [root : (& str)]
    [checked : (& checked-l Plan)]
    [guard : bool]) : Step
    (let
      [dirs : (& checked-l (Slice String)) (string_vec.view (& checked.dirs))]
      (for [i (iterator.range 0 (length dirs))]
        (try (open-dir! session root (& (array-ref dirs i)) guard))))
    (Ok)))

(cfg
  (not windows)
  (define (fault! [session : (& session-l Session)] [step : i64] [index : i64]) : Step
    (match (session.fault step index)
      [(Continue) (Ok)]
      [(Fail) (Err (RolledBack "injected failure"))]
      [(Crash) (Err Interrupted)])))

;; Restore every destination holding its new bytes from its verified backup.
;; Idempotent, so commit rollback and recovery share it.
(cfg
  (not windows)
  (define (restore-all
    [session : (& session-l Session)]
    [checked : (& checked-l Plan)]
    [journal : (& journal-l Record)]) : Step
    (let
      [dests : (& checked-l (Slice Dest)) (dest_vec.view (& checked.dests))]
      [entries : (& journal-l (Slice Entry))
        (entry_vec.view (& journal.entries))]
      (for [p (iterator.range 0 (length dests))]
        (let
          [d (& (array-ref dests p))]
          [e (& (array-ref entries p))]
          [backup : String (owned-name (& journal.tx) p ".old")]
          [current : String (s-digest session (& d.parent) (& d.name))]
          (try (fault! session step-restore p))
          (unless
            (or
              (string.eq (& current) (& e.old))
              (and
                (string.eq (& current) (& e.new))
                (string.eq
                  (& (s-digest session (& d.parent) (& backup)))
                  (& e.old))
                (ok? (s-rename session (& d.parent) (& backup) (& d.name) true))
                (string.eq
                  (& (s-digest session (& d.parent) (& d.name)))
                  (& e.old))))
            (return (Err (RecoveryRequired (dest-path d))))))))
    (Ok)))

;; Remove the journal first, then every owned entry and pointer.
(cfg
  (not windows)
  (define (finish
    [session : (& session-l Session)]
    [checked : (& checked-l Plan)]
    [tx : (& str)]
    [done : Outcome]) : Outcome
    (let
      [coord : String (coordinator checked)]
      [clean : bool
        (and
          (s-unlink session (& coord) (& journal-name))
          (s-unlink session (& coord) (& journal-next-name))
          (s-flush session (& coord)))]
      [dests : (& checked-l (Slice Dest)) (dest_vec.view (& checked.dests))]
      [dirs : (& checked-l (Slice String)) (string_vec.view (& checked.dirs))]
      (match (session.fault step-cleanup 0)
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
              (s-unlink session (& d.parent) (& (owned-name tx p ".new")))
              (s-unlink session (& d.parent) (& (owned-name tx p ".old")))))))
      (for [i (iterator.range 0 (length dirs))]
        (set!
          clean
          (and
            clean
            (s-unlink session (& (array-ref dirs i)) (& pointer-name))
            (s-flush session (& (array-ref dirs i))))))
      (if clean
        done
        (CleanupFailed (shown (& coord)))))))

(cfg
  (not windows)
  (define (staged
    [session : (& session-l Session)]
    [d : (& Dest)]
    [name : (& str)]
    [data : (& str)]
    [digest : (& str)]
    [snapshot : (& lx.FsLinuxRootedSourceSnapshot)]) : Step
    (let
      [result : lx.FsLinuxRootedResult
        (s-write session (& d.parent) name data snapshot true)]
      (cond
        [(not (ok? result))
          (Err (RolledBack (failure (& (dest-path d)) result)))]
        [(not (string.eq (& (s-digest session (& d.parent) name)) digest))
          (Err
            (RolledBack (failure (& (dest-path d)) LinuxRootedSourceChanged)))]
        [else (Ok)]))))

;; Pointers, then verified stages and backups, then the restore-old journal.
(cfg
  (not windows)
  (define (prepare
    [session : (& session-l Session)]
    [checked : (& checked-l Plan)]
    [candidates : (& candidates-l candidate_vec.Vec)]
    [snapshots : (& snapshots-l snapshot_vec.Vec)]
    [journal : (& journal-l Record)]) : Step
    (let
      [dirs : (& checked-l (Slice String)) (string_vec.view (& checked.dirs))]
      [dests : (& checked-l (Slice Dest)) (dest_vec.view (& checked.dests))]
      [inputs : (& candidates-l (Slice Candidate))
        (candidate_vec.view candidates)]
      [snaps : (& snapshots-l (Slice lx.FsLinuxRootedSourceSnapshot))
        (snapshot_vec.view snapshots)]
      [entries : (& journal-l (Slice Entry))
        (entry_vec.view (& journal.entries))]
      [coord : String (coordinator checked)]
      [none : lx.FsLinuxRootedSourceSnapshot
        (lx.linux-rooted-failed-source-snapshot LinuxRootedClosed)]
      (for [i (iterator.range 0 (length dirs))]
        (let
          [path (& (array-ref dirs i))]
          [pointer : Record
            (Record (string.copy (& journal.tx)) 0 (entry_vec.new))]
          (for [p (iterator.range 0 (length dests))]
            (let
              [d (& (array-ref dests p))]
              [e (& (array-ref entries p))]
              (when
                (string.eq (& d.parent) path)
                (entry_vec.push-ref!
                  (&mut pointer.entries)
                  (Entry
                    p
                    (string.copy (& e.old))
                    (string.copy (& e.new))
                    (string.copy (& d.name)))))))
          (try (fault! session step-pointer i))
          (let
            [result : lx.FsLinuxRootedResult
              (s-write
                session
                path
                (& pointer-name)
                (&
                  (encode
                    (& pointer-header)
                    (& pointer)
                    (- (depth path) (depth (& coord)))))
                (& none)
                false)]
            (unless
              (ok? result)
              (return (Err (RolledBack (failure (& (shown path)) result))))))))
      (for [p (iterator.range 0 (length dests))]
        (let
          [d (& (array-ref dests p))]
          [c (& (array-ref inputs d.candidate))]
          [e (& (array-ref entries p))]
          [snapshot (& (array-ref snaps p))]
          (try (fault! session step-stage p))
          (try
            (staged
              session
              d
              (& (owned-name (& journal.tx) p ".new"))
              (& c.replacement)
              (& e.new)
              snapshot))
          (try (fault! session step-backup p))
          (try
            (staged
              session
              d
              (& (owned-name (& journal.tx) p ".old"))
              (& c.original)
              (& e.old)
              snapshot))))
      (try (fault! session step-journal 0))
      (if (publish-record
        session
        (& coord)
        (& (encode (& journal-header) journal 0))
        false)
        (Ok)
        (Err (RolledBack (shown (& coord))))))))

;; Replace every destination in order, verify each, then decide keep-new.
(cfg
  (not windows)
  (define (cutover
    [session : (& session-l Session)]
    [checked : (& checked-l Plan)]
    [journal : (& journal-l Record)]) : Step
    (let
      [dests : (& checked-l (Slice Dest)) (dest_vec.view (& checked.dests))]
      [entries : (& journal-l (Slice Entry))
        (entry_vec.view (& journal.entries))]
      [coord : String (coordinator checked)]
      (for [p (iterator.range 0 (length dests))]
        (let
          [d (& (array-ref dests p))]
          (try (fault! session step-replace p))
          (let
            [result : lx.FsLinuxRootedResult
              (s-rename
                session
                (& d.parent)
                (& (owned-name (& journal.tx) p ".new"))
                (& d.name)
                true)]
            (unless
              (ok? result)
              (return (Err (RolledBack (failure (& (dest-path d)) result))))))
          (try (fault! session step-replaced p))
          (unless
            (string.eq
              (& (s-digest session (& d.parent) (& d.name)))
              (& (array-ref entries p).new))
            (return (Err (RolledBack (dest-path d)))))))
      (try (fault! session step-decision 0))
      (if (publish-record
        session
        (& coord)
        (& (encode (& journal-header) journal 1))
        true)
        (Ok)
        (Err (RolledBack (shown (& coord))))))))

(cfg
  (not windows)
  (define (build-journal
    [checked : (& checked-l Plan)]
    [candidates : (& candidates-l candidate_vec.Vec)]
    [tx : String]) : Record
    (let
      [journal : Record (Record tx 0 (entry_vec.new))]
      [dests : (& checked-l (Slice Dest)) (dest_vec.view (& checked.dests))]
      [inputs : (& candidates-l (Slice Candidate))
        (candidate_vec.view candidates)]
      [coord : String (coordinator checked)]
      (for [p (iterator.range 0 (length dests))]
        (let
          [d (& (array-ref dests p))]
          [c (& (array-ref inputs d.candidate))]
          (entry_vec.push-ref!
            (&mut journal.entries)
            (Entry
              p
              (hex-digest (byte_buf.str-as-bytes (& c.original)))
              (hex-digest (byte_buf.str-as-bytes (& c.replacement)))
              (relative (& (dest-path d)) (& coord))))))
      journal)))

(cfg
  (not windows)
  (define (check-idle
    [session : (& session-l Session)]
    [checked : (& checked-l Plan)]) : Step
    (let
      [dirs : (& checked-l (Slice String)) (string_vec.view (& checked.dirs))]
      (for [i (iterator.range 0 (length dirs))]
        (match (s-read session (& (array-ref dirs i)) (& pointer-name) 0)
          [(Missing) unit]
          [_ (return (Err (RecoveryRequired (shown (& (array-ref dirs i))))))])))
    (Ok)))

(cfg
  (not windows)
  (define (commit-linux
    [session : (&mut session-l Session)]
    [root : (& str)]
    [checked : (& checked-l Plan)]
    [candidates : (& candidates-l candidate_vec.Vec)]) : Outcome
    (let
      [snapshots : snapshot_vec.Vec (snapshot_vec.new)]
      [tx : String (new-tx)]
      (match (open-plan! session root checked true)
        [(Err outcome) (return outcome)]
        [(Ok) unit])
      (match (check-idle session checked)
        [(Err outcome) (return outcome)]
        [(Ok) unit])
      (match (admit session checked candidates (&mut snapshots))
        [(Err outcome) (return outcome)]
        [(Ok) unit])
      (when
        (= (string.string-length (& tx)) 0)
        (return (RolledBack "transaction id unavailable")))
      (let
        [journal : Record (build-journal checked candidates tx)]
        (match (prepare session checked candidates (& snapshots) (& journal))
          [(Err (Interrupted)) (return Interrupted)]
          [(Err outcome)
            (return (finish session checked (& journal.tx) outcome))]
          [(Ok) unit])
        (match (cutover session checked (& journal))
          [(Err (Interrupted)) Interrupted]
          [(Err outcome)
            (match (restore-all session checked (& journal))
              [(Err failed) failed]
              [(Ok) (finish session checked (& journal.tx) outcome)])]
          [(Ok) (finish session checked (& journal.tx) Committed)])))))

;; Side-effect-free observation: no guard, stage, pointer or journal.
(define (preflight
  [root : (& str)]
  [checked : (& checked-l Plan)]
  [candidates : (& candidates-l candidate_vec.Vec)]) : Outcome
  (cfg
    windows
    (windows-unsupported)
    (with
      ([session (new-session no-faults never-cancelled 0) cleanup-session])
      (match (open-plan! (&mut session) root checked false)
        [(Err outcome) (return outcome)]
        [(Ok) unit])
      (let
        [snapshots : snapshot_vec.Vec (snapshot_vec.new)]
        (match (admit (& session) checked candidates (&mut snapshots))
          [(Err outcome) outcome]
          [(Ok) Ready])))))

;; Commit the plan. Every refusal or handled failure leaves the complete old
;; set authoritative; Interrupted and RecoveryRequired leave a record that
;; `recover` resolves.
(define (commit
  [root : (& str)]
  [checked : (& checked-l Plan)]
  [candidates : (& candidates-l candidate_vec.Vec)]
  [fault : (-> i64 i64 Fault)]
  [cancel : (-> bool)]
  [deadline-ms : i64]) : Outcome
  (cfg
    windows
    (windows-unsupported)
    (with
      ([session (new-session fault cancel deadline-ms) cleanup-session])
      (commit-linux (&mut session) root checked candidates))))

;; Without a journal no destination changed: drop the pointer's owned entries.
(cfg
  (not windows)
  (define (clean-orphan
    [session : (& session-l Session)]
    [path : (& str)]
    [pointer : (& pointer-l Record)]) : Outcome
    (let
      [owned : (& pointer-l (Slice Entry)) (entry_vec.view (& pointer.entries))]
      (for [i (iterator.range 0 (length owned))]
        (let
          [p : i64 (array-ref owned i).index]
          (unless
            (and
              (s-unlink session path (& (owned-name (& pointer.tx) p ".new")))
              (s-unlink session path (& (owned-name (& pointer.tx) p ".old"))))
            (return (CleanupFailed (shown path))))))
      (if (and (s-unlink session path (& pointer-name)) (s-flush session path))
        Recovered
        (CleanupFailed (shown path))))))

(cfg
  (not windows)
  (define (read-pointer [session : (& session-l Session)] [path : (& str)]) : RecordResult
    (match (s-read session path (& pointer-name) max-record-bytes)
      [(Found text) (decode (& text) (& pointer-header))]
      [(Missing) (Err "")]
      [(Failed _) (Err "pointer")])))

;; Rebuild the canonical plan from a journal; any disagreement fails closed.
(define (journal-plan [journal : (& journal-l Record)] [coord : (& str)]) : PlanResult
  (let
    [candidates : candidate_vec.Vec (candidate_vec.new)]
    [entries (entry_vec.view (& journal.entries))]
    (for [i (iterator.range 0 (length entries))]
      (candidate_vec.push-ref!
        (&mut candidates)
        (Candidate (join coord (& (array-ref entries i).path)) "" "x")))
    (match (plan (& candidates))
      [(Ok checked)
        (let
          [dests (dest_vec.view (& checked.dests))]
          (if (and
            (string.eq (& (coordinator (& checked))) coord)
            (= (length dests) (length entries))
            (all? [p (iterator.range 0 (length dests))]
              (and
                (= (array-ref dests p).candidate p)
                (= (array-ref entries p).index p))))
            (Ok checked)
            (Err (RecoveryRequired (shown coord)))))]
      [(Err _) (Err (RecoveryRequired (shown coord)))])))

(cfg
  (not windows)
  (define (recover-linux
    [session : (&mut session-l Session)]
    [root : (& str)]
    [path : (& str)]) : Outcome
    (let
      [required : Outcome (RecoveryRequired (shown path))]
      (match (open-dir! session root path true)
        [(Err outcome) (return outcome)]
        [(Ok) unit])
      (let
        [pointer : Record
          (match (read-pointer session path)
            [(Ok pointer) pointer]
            [(Err message)
              (return
                (if (= (string.string-length (& message)) 0)
                  Unchanged
                  required))])]
        [coord : String (ancestor path pointer.value)]
        (when (string.eq (& coord) "?") (return required))
        (match (open-dir! session root (& coord) true)
          [(Err outcome) (return outcome)]
          [(Ok) unit])
        (unless
          (s-unlink session (& coord) (& journal-next-name))
          (return required))
        (let
          [journal : Record
            (match (s-read session (& coord) (& journal-name) max-record-bytes)
              [(Missing) (return (clean-orphan session path (& pointer)))]
              [(Failed _) (return required)]
              [(Found text)
                (match (decode (& text) (& journal-header))
                  [(Ok journal) journal]
                  [(Err _) (return required)])])]
          [checked : Plan
            (match (journal-plan (& journal) (& coord))
              [(Ok checked) checked]
              [(Err outcome) (return outcome)])]
          [dirs (string_vec.view (& checked.dirs))]
          [dests (dest_vec.view (& checked.dests))]
          [entries (entry_vec.view (& journal.entries))]
          (unless (string.eq (& journal.tx) (& pointer.tx)) (return required))
          (match (open-plan! session root (& checked) true)
            [(Err outcome) (return outcome)]
            [(Ok) unit])
          (for [i (iterator.range 0 (length dirs))]
            (match (read-pointer session (& (array-ref dirs i)))
              [(Ok other)
                (unless
                  (string.eq (& other.tx) (& journal.tx))
                  (return required))]
              [(Err _) (return required)]))
          (if (= journal.value 1)
            (for [p (iterator.range 0 (length dests))]
              (let
                [d (& (array-ref dests p))]
                (unless
                  (string.eq
                    (& (s-digest session (& d.parent) (& d.name)))
                    (& (array-ref entries p).new))
                  (return (RecoveryRequired (dest-path d))))))
            (match (restore-all session (& checked) (& journal))
              [(Err outcome) (return outcome)]
              [(Ok) unit]))
          (finish session (& checked) (& journal.tx) Recovered))))))

;; Finish the transaction whose pointer lives in directory `path` (relative
;; to `root`): the complete old set under restore-old, the complete new set
;; under keep-new. Unchanged when no pointer is present.
(define (recover
  [root : (& str)]
  [path : (& str)]
  [fault : (-> i64 i64 Fault)]
  [cancel : (-> bool)]
  [deadline-ms : i64]) : Outcome
  (cfg
    windows
    (windows-unsupported)
    (with
      ([session (new-session fault cancel deadline-ms) cleanup-session])
      (recover-linux (&mut session) root path))))

(define (windows-unsupported) : Outcome
  (Unsupported
    "rooted source snapshots and guards are not available on Windows (#7560, #7109)"))