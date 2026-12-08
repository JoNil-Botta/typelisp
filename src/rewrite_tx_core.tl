;; rewrite_tx_core.tl - Recoverable multi-file source rewrite transactions.
;;
;; A caller supplies every destination's exact original bytes and its complete
;; replacement. The plan is pure; preflight observes without writing; commit
;; and recover share one guarded, journaled state machine (rewrite_tx_linux).
;; Destinations are paths below a caller root.
;;
;; Records, all inside destination parents:
;; - `.tlrw.lock`: permanent per-directory guard, locked in plan order.
;; - `.tlrw.pending`: this directory's pointer: tx id, levels up to the
;;   coordinator and owned entry indices only. Written before any stage.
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
(import stdlib.clone)
(import stdlib.crypto_sha256 as sha256)
(import stdlib.eq)
(import stdlib.iterator)
(import stdlib.sort)
(import stdlib.string)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.vector)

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
(define step-decided : i64
  10)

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

(eq.gen Dest)

(clone.gen-clone Dest)

(import (vector.vector Dest) as dest_vec)
(import (vector.vector String) as string_vec)
(import (sort.vec Dest) as dest_sort)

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

(define (dest-less? [left : Dest] [right : Dest]) : bool
  (if (string.eq (& left.parent) (& right.parent))
    (sort.string-less-borrowed? (& left.name) (& right.name))
    (sort.string-less-borrowed? (& left.parent) (& right.parent))))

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
    [view (string_vec.view dirs)]
    (for [i (iterator.range 0 (length view))]
      (when (string.eq (& (array-ref view i)) path) (set! found i)))
    found))

;; Normalize: validate paths, collapse exact duplicates, reject conflicting
;; duplicates, drop unchanged candidates and order by (parent, name).
(define (plan [candidates : (& candidates-l candidate_vec.Vec)]) : PlanResult
  (let
    [dests : dest_vec.Vec (dest_vec.new)]
    [view (candidate_vec.view candidates)]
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
    (dest_sort.sort! (&mut dests) dest-less?)
    (let
      [unique : dest_vec.Vec (dest_vec.new)]
      [dirs : string_vec.Vec (string_vec.new)]
      [prefix : i64 -1]
      [first-parent : String ""]
      [all (dest_vec.view (& dests))]
      (for [i (iterator.range 0 (length all))]
        (let
          [d (& (array-ref all i))]
          [dup : bool
            (and
              (> i 0)
              (let
                [prev (& (array-ref all (- i 1)))]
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
    [view (candidate_vec.view candidates)]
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
;; coordinator; entries = only the indices owned in that directory).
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
    [entries (entry_vec.view (& record.entries))]
    (for [i (iterator.range 0 (length entries))]
      (let
        [e (& (array-ref entries i))]
        (set!
          text
          (str_cat.str-cat
            (& text)
            "dest "
            (string.int->string e.index)
            (if (= (string.string-length (& e.path)) 0)
              (string.copy "")
              (str_cat.str-cat " " (& e.old) " " (& e.new) " " (& e.path)))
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
    [pointer? : bool (string.eq header (& pointer-header))]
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
        [len : i64 (string.string-length (& rest))]
        [sp : i64
          (if pointer?
            len
            (string.index-of-byte (& rest) 0 (cast ' ' : u8)))]
        [n : i64
          (if (> sp 0)
            (parse-count (string.substring-view (& rest) 0 sp))
            -1)]
        (unless
          (and (> n last) (or pointer? (> len (+ sp 131))))
          (return (Err "record entry")))
        (let
          [entry : Entry
            (if pointer?
              (Entry n "" "" "")
              (Entry
                n
                (string.copy (string.substring-view (& rest) (+ sp 1) 64))
                (string.copy (string.substring-view (& rest) (+ sp 66) 64))
                (string.copy
                  (string.substring-view (& rest) (+ sp 131) (- len (+ sp 131))))))]
          (unless
            (or
              pointer?
              (and
                (hex-ok? (& entry.old) 64)
                (hex-ok? (& entry.new) 64)
                (tuple-ref (split-path (& entry.path)) 0)))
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
      (set!
        end
        (if (> end 0)
          (- end 1)
          0))
      (set! left (- left 1)))
    (string.copy (string.substring-view path 0 end))))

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

(define (shown [path : (& str)]) : String
  (if (= (string.string-length path) 0)
    "."
    (string.copy path)))

(define (coordinator [checked : (& checked-l Plan)]) : String
  (let
    [view (string_vec.view (& checked.dirs))]
    (string.copy (& (array-ref view checked.coordinator)))))

(define (dest-path [d : (& Dest)]) : String
  (join (& d.parent) (& d.name)))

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

(cfg (not windows) (import rewrite_tx_linux as linux))

;; Side-effect-free observation: no guard, stage, pointer or journal.
(cfg
  (not windows)
  (define (preflight
    [root : (& str)]
    [checked : (& checked-l Plan)]
    [candidates : (& candidates-l candidate_vec.Vec)]) : Outcome
    (linux.preflight root checked candidates)))

;; Commit the plan. Every refusal or handled failure leaves the complete old
;; set authoritative; Interrupted and RecoveryRequired leave a record that
;; `recover` resolves, and CleanupFailed after the decision keeps the new set.
(cfg
  (not windows)
  (define (commit
    [root : (& str)]
    [checked : (& checked-l Plan)]
    [candidates : (& candidates-l candidate_vec.Vec)]
    [fault : (-> i64 i64 Fault)]
    [cancel : (-> bool)]
    [deadline-ms : i64]) : Outcome
    (linux.commit root checked candidates fault cancel deadline-ms)))

;; Finish the transaction whose pointer lives in directory `path` (relative
;; to `root`): the complete old set under restore-old, the complete new set
;; under keep-new. Unchanged when no pointer is present.
(cfg
  (not windows)
  (define (recover
    [root : (& str)]
    [path : (& str)]
    [fault : (-> i64 i64 Fault)]
    [cancel : (-> bool)]
    [deadline-ms : i64]) : Outcome
    (linux.recover root path fault cancel deadline-ms)))

;; Windows: the same entry points refuse before any side effect.
(cfg
  windows
  (define (preflight
    [_root : (& str)]
    [_checked : (& checked-l Plan)]
    [_candidates : (& candidates-l candidate_vec.Vec)]) : Outcome
    (windows-unsupported)))

(cfg
  windows
  (define (commit
    [_root : (& str)]
    [_checked : (& checked-l Plan)]
    [_candidates : (& candidates-l candidate_vec.Vec)]
    [_fault : (-> i64 i64 Fault)]
    [_cancel : (-> bool)]
    [_deadline-ms : i64]) : Outcome
    (windows-unsupported)))

(cfg
  windows
  (define (recover
    [_root : (& str)]
    [_path : (& str)]
    [_fault : (-> i64 i64 Fault)]
    [_cancel : (-> bool)]
    [_deadline-ms : i64]) : Outcome
    (windows-unsupported)))

(define (windows-unsupported) : Outcome
  (Unsupported
    "rooted source snapshots and guards are not available on Windows (#7560, #7109)"))