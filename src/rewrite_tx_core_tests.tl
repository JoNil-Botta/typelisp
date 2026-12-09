;; rewrite_tx_core_tests.tl - Plan, codec, commit, crash/recovery, rollback,
;; concurrency and link-refusal coverage for rewrite_tx_core.
(import rewrite_tx_core as tx)
(import rewrite_tx_publish as rtx)
(import stdlib.byte_buf)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.process)
(import stdlib.string)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.vector)
(import (vector.vector tx.Candidate core) as candidate_vec)
(import (vector.vector tx.Dest) as dest_vec)
(import (vector.vector tx.Entry core) as entry_vec)
(import (vector.vector String) as string_vec)
(cfg (not windows) (import stdlib.fs_rooted_linux as lx))
(cfg windows (import stdlib.fs_rooted_windows as win))
(import stdlib.time)

(define failures : i64
  0)

(define (expect [ok : bool] [label : (& str)]) : unit
  (unless
    ok
    (io.print-format "rewrite_tx FAIL: {}\n" (string.copy label))
    (set! failures (+ failures 1))))

(define (kind [outcome : (& tx.Outcome)]) : String
  (match outcome
    [(Unchanged) "Unchanged"]
    [(Ready) "Ready"]
    [(Committed) "Committed"]
    [(Recovered) "Recovered"]
    [(Invalid _) "Invalid"]
    [(Unsupported _) "Unsupported"]
    [(Stale _) "Stale"]
    [(Conflict _) "Conflict"]
    [(RolledBack _) "RolledBack"]
    [(RecoveryRequired _) "RecoveryRequired"]
    [(CleanupFailed _) "CleanupFailed"]
    [(Interrupted) "Interrupted"]))

(define (expect-kind [outcome : tx.Outcome] [want : (& str)] [label : (& str)]) : unit
  (let
    [got : String (kind (& outcome))]
    (unless
      (string.eq (& got) want)
      (io.print-format
        "rewrite_tx got {} want {}: "
        (string.copy (& got))
        (string.copy want)))
    (expect (string.eq (& got) want) label)))

(define (add!
  [v : (&mut candidate_vec.Vec)]
  [path : (& str)]
  [old : (& str)]
  [new : (& str)]) : unit
  (candidate_vec.push-ref!
    v
    (tx.Candidate (string.copy path) (string.copy old) (string.copy new))))

(define (one [path : (& str)] [old : (& str)] [new : (& str)]) : candidate_vec.Vec
  (let
    [v : candidate_vec.Vec (candidate_vec.new)]
    (add! (&mut v) path old new)
    v))

(define (planned [v : (& candidate_vec.Vec)]) : tx.Plan
  (match (tx.plan v)
    [(Ok checked) checked]
    [(Err _) (io.panic "rewrite_tx: plan rejected")]))

(define (plan-kind [v : (& candidate_vec.Vec)]) : String
  (match (tx.plan v)
    [(Ok _) "Ok"]
    [(Err outcome) (kind (& outcome))]))

(define (plan-tests) : unit
  (let
    [v : candidate_vec.Vec (candidate_vec.new)]
    (add! (&mut v) "b/x" "1" "2")
    (add! (&mut v) "a/y" "1" "2")
    (add! (&mut v) "a/x" "1" "2")
    (add! (&mut v) "a/x" "1" "2")
    (add! (&mut v) "c/z" "1" "1")
    (let
      [checked : tx.Plan (planned (& v))]
      [dests (dest_vec.view (& checked.dests))]
      [dirs (string_vec.view (& checked.dirs))]
      (expect (= (length dests) 3) "plan dedupes and drops unchanged")
      (expect
        (and
          (string.eq (& (tx.dest-path (& (array-ref dests 0)))) "a/x")
          (string.eq (& (tx.dest-path (& (array-ref dests 1)))) "a/y")
          (string.eq (& (tx.dest-path (& (array-ref dests 2)))) "b/x")
          (= (array-ref dests 0).candidate 2))
        "plan orders by parent then name")
      (expect
        (and
          (= (length dirs) 3)
          (string.eq (& (array-ref dirs 0)) "")
          (string.eq (& (tx.coordinator (& checked))) ""))
        "plan coordinator is the deepest common directory")))
  (let
    [v : candidate_vec.Vec (candidate_vec.new)]
    (add! (&mut v) "p/q/a" "1" "2")
    (add! (&mut v) "p/q/r/b" "1" "2")
    (expect
      (string.eq (& (tx.coordinator (& (planned (& v))))) "p/q")
      "nested coordinator"))
  (let
    [v : candidate_vec.Vec (candidate_vec.new)]
    (add! (&mut v) "a/x" "1" "2")
    (add! (&mut v) "a/x" "1" "3")
    (expect (string.eq (& (plan-kind (& v))) "Invalid") "conflicting duplicate"))
  (let
    [escapes : (Array String 9)
      (array "../x" "/abs" "a//b" "a/./b" "" "a\\b" ".tlrw.lock" "a/" "a/../b")]
    (for [path (& escapes)]
      (expect
        (string.eq (& (plan-kind (& (one path "1" "2")))) "Invalid")
        (& (str_cat.str-cat "escape rejected: " path)))))
  (expect
    (string.eq (& (plan-kind (& (one "a" "same" "same")))) "Unchanged")
    "all unchanged"))

(define (codec-tests) : unit
  (let
    [entries : entry_vec.Vec (entry_vec.new)]
    [hash : String (tx.hex-digest (byte_buf.str-as-bytes "x"))]
    (entry_vec.push-ref!
      (&mut entries)
      (tx.Entry 3 (string.copy (& hash)) (string.copy (& hash)) "a b/c"))
    (let
      [record : tx.Record
        (tx.Record "0123456789abcdef0123456789abcdef" 0 entries)]
      [text : String (tx.encode (& tx.journal-header) (& record) 1)]
      (match (tx.decode (& text) (& tx.journal-header))
        [(Ok back)
          (expect
            (and
              (= back.value 1)
              (= (entry_vec.len (& back.entries)) 1)
              (string.eq (& back.tx) (& record.tx)))
            "record round trip")]
        [(Err _) (expect false "record decodes")])
      (match (tx.decode (& text) (& tx.pointer-header))
        [(Ok _) (expect false "record kind checked")]
        [(Err _) unit])
      (match (tx.decode
        (& (string.replace (string.copy (& text)) "value 1" "value 0"))
        (& tx.journal-header))
        [(Ok _) (expect false "tampered record rejected")]
        [(Err _) unit])
      (match (tx.decode
        (& (str_cat.str-cat (& text) "x"))
        (& tx.journal-header))
        [(Ok _) (expect false "trailing bytes rejected")]
        [(Err _) unit])))
  (expect (string.eq (& (tx.ancestor "a/b/c" 2)) "a") "ancestor")
  (expect (string.eq (& (tx.ancestor "a" 2)) "?") "ancestor outside root"))

;; ---------------------------------------------------------------------------
;; Filesystem fixtures. Windows has no POSIX modes or tools: its fixture uses
;; stdlib.fs, and the mode checks hold on Linux only.
(define (child [root : (& str)] [path : (& str)]) : String
  (str_cat.str-cat root "/" path))

(define (run! [tool : (& str)] [a : (& str)] [b : (& str)] [c : (& str)]) : String
  (match (process.output
    (process.command
      (string.copy tool)
      (process.args-cons
        (string.copy a)
        (process.args-cons
          (string.copy b)
          (if (= (string.string-length c) 0)
            (process.args-empty)
            (process.args-cons (string.copy c) (process.args-empty)))))))
    [(OkProcessOutput output) (process.output-stdout (& output))]
    [(ErrProcessOutput _) (io.panic "rewrite_tx: fixture tool failed")]))

(define (write! [root : (& str)] [path : (& str)] [text : (& str)]) : unit
  (match (io.try-write-file (& (child root path)) (byte_buf.str-as-bytes text))
    [(OkIoUnit) unit]
    [(ErrIoUnit _) (io.panic "rewrite_tx: fixture write failed")]))

(define (read [root : (& str)] [path : (& str)]) : String
  (match (io.try-read-file (& (child root path)))
    [(OkIoBytes buf) (byte_buf.to-string buf)]
    [(ErrIoBytes _) "<missing>"]))

(cfg
  (not windows)
  (define (mode? [root : (& str)] [path : (& str)] [want : (& str)]) : bool
    (string.eq
      (&
        (string.trim (& (run! "/usr/bin/stat" "-c" "%a" (& (child root path))))))
      want)))

(cfg
  windows
  (define (mode? [_root : (& str)] [_path : (& str)] [_want : (& str)]) : bool
    true))

;; Remove every file in `dir` below `root`; directories stay.
(cfg
  windows
  (define (clear-files! [root : (& str)] [dir : (& str)]) : unit
    (let
      [base : String
        (if (= (string.string-length dir) 0)
          (string.copy root)
          (child root dir))]
      [listing : String (fs.read-dir (string.copy (& base)))]
      [start : i64 0]
      (while (< start (string.string-length (& listing)))
        (let
          [end : i64 (string.index-of-byte (& listing) start (cast '\n' : u8))]
          [stop : i64
            (if (< end 0)
              (string.string-length (& listing))
              end)]
          [name : String
            (string.copy
              (string.substring-view (& listing) start (- stop start)))]
          (when
            (> (string.string-length (& name)) 0)
            (match (fs.try-remove-file-if-exists (& (child (& base) (& name))))
              [(OkIoUnit) unit]
              [(ErrIoUnit _) unit]))
          (set! start (+ stop 1)))))))

(cfg
  windows
  (define (make-dir! [path : (& str)]) : unit
    (match (fs.try-mkdir-if-missing path)
      [(OkIoUnit) unit]
      [(ErrIoUnit _) (io.panic "rewrite_tx: fixture directory failed")])))

;; No record, guard included, remains once a transaction resolves.
(define (clean? [root : (& str)] [dir : (& str)]) : bool
  (let
    [listing : String
      (fs.read-dir
        (if (= (string.string-length dir) 0)
          (string.copy root)
          (child root dir)))]
    (not (string.contains (& listing) ".tlrw"))))

(define (all-clean? [root : (& str)]) : bool
  (and (clean? root "") (clean? root "a") (clean? root "b")))

(define originals : (Array String 3)
  (array "ax-old\r\n" "ay-old\n" "bz-old é\n"))

;; root/a/x (0755), root/a/y (0600), root/b/z (0644).
(cfg
  (not windows)
  (define (fixture [root : (& str)]) : unit
    (run! "/bin/rm" "-rf" root "")
    (run! "/bin/mkdir" "-p" (& (child root "a")) "")
    (run! "/bin/mkdir" "-p" (& (child root "b")) "")
    (write! root "a/x" (& (array-ref originals 0)))
    (write! root "a/y" (& (array-ref originals 1)))
    (write! root "b/z" (& (array-ref originals 2)))
    (run! "/bin/chmod" "755" (& (child root "a/x")) "")
    (run! "/bin/chmod" "600" (& (child root "a/y")) "")
    (run! "/bin/chmod" "644" (& (child root "b/z")) "")
    unit))

;; root/a/x, root/a/y and root/b/z, with every other file removed.
(cfg
  windows
  (define (fixture [root : (& str)]) : unit
    (make-dir! root)
    (make-dir! (& (child root "a")))
    (make-dir! (& (child root "b")))
    (clear-files! root "")
    (clear-files! root "a")
    (clear-files! root "b")
    (write! root "a/x" (& (array-ref originals 0)))
    (write! root "a/y" (& (array-ref originals 1)))
    (write! root "b/z" (& (array-ref originals 2)))
    unit))

(define (three) : candidate_vec.Vec
  (let
    [v : candidate_vec.Vec (candidate_vec.new)]
    (add! (&mut v) "b/z" (& (array-ref originals 2)) "bz-new\n")
    (add! (&mut v) "a/x" (& (array-ref originals 0)) "ax-new\r\n")
    (add! (&mut v) "a/y" (& (array-ref originals 1)) "ay-new\n")
    v))

(define (old-set? [root : (& str)]) : bool
  (and
    (string.eq (& (read root "a/x")) (& (array-ref originals 0)))
    (string.eq (& (read root "a/y")) (& (array-ref originals 1)))
    (string.eq (& (read root "b/z")) (& (array-ref originals 2)))))

(define (new-set? [root : (& str)]) : bool
  (and
    (string.eq (& (read root "a/x")) "ax-new\r\n")
    (string.eq (& (read root "a/y")) "ay-new\n")
    (string.eq (& (read root "b/z")) "bz-new\n")))

(define (modes-kept? [root : (& str)]) : bool
  (and
    (mode? root "a/x" "755")
    (mode? root "a/y" "600")
    (mode? root "b/z" "644")))

(define (commit-with
  [root : (& str)]
  [v : (& candidate_vec.Vec)]
  [fault : (-> i64 i64 tx.Fault)]) : tx.Outcome
  (rtx.commit root (& (planned v)) v fault tx.never-cancelled 0))

(define (fault-at [step : i64] [index : i64] [action : tx.Fault]) : (->
    i64
    i64
    tx.Fault)
  (lambda ([s : i64] [i : i64]) : tx.Fault
    (if (and (= s step) (= i index))
      action
      Continue)))

(define (recover-all [root : (& str)]) : String
  (let
    [result : String "Unchanged"]
    [dirs : (Array String 3) (array "" "a" "b")]
    (for [dir (& dirs)]
      (let
        [outcome : tx.Outcome
          (rtx.recover root dir tx.no-faults tx.never-cancelled 0)]
        [got : String (kind (& outcome))]
        (unless (string.eq (& got) "Unchanged") (set! result got))))
    result))

(define (success-tests [root : (& str)]) : unit
  (fixture root)
  (let
    [v : candidate_vec.Vec (three)]
    (expect-kind
      (rtx.preflight root (& (planned (& v))) (& v))
      "Ready"
      "preflight ready")
    (expect
      (not (string.contains (& (fs.read-dir (child root "a"))) ".tlrw"))
      "preflight creates nothing")
    (expect-kind
      (commit-with root (& v) tx.no-faults)
      "Committed"
      "multi-file commit")
    (expect (new-set? root) "new set committed")
    (expect (modes-kept? root) "permissions preserved")
    (expect (all-clean? root) "commit leaves no record")
    (expect-kind
      (commit-with root (& v) tx.no-faults)
      "Stale"
      "second commit is stale")
    (expect (new-set? root) "stale leaves sources"))
  (fixture root)
  (expect-kind
    (commit-with
      root
      (& (one "a/y" (& (array-ref originals 1)) "one\n"))
      tx.no-faults)
    "Committed"
    "single-file commit")
  (expect
    (and (string.eq (& (read root "a/y")) "one\n") (mode? root "a/y" "600"))
    "single-file bytes and mode")
  (fixture root)
  (expect-kind
    (commit-with root (& (one "a/y" "not the original" "x")) tx.no-faults)
    "Stale"
    "stale original")
  (expect-kind
    (commit-with root (& (one "a/missing" "x" "y")) tx.no-faults)
    "Invalid"
    "missing destination")
  (expect (and (old-set? root) (all-clean? root)) "refusals change nothing")
  ;; A race after side-effect-free preflight is caught under the guards.
  (let
    [v : candidate_vec.Vec (three)]
    (expect-kind
      (rtx.preflight root (& (planned (& v))) (& v))
      "Ready"
      "preflight before race")
    (write! root "b/z" "raced\n")
    (expect-kind
      (commit-with root (& v) tx.no-faults)
      "Stale"
      "race caught under guards")
    (expect
      (and
        (string.eq (& (read root "a/x")) (& (array-ref originals 0)))
        (all-clean? root))
      "race leaves sources")))

(define step-names : (Array i64 9)
  (array
    tx.step-pointer
    tx.step-stage
    tx.step-backup
    tx.step-journal
    tx.step-replace
    tx.step-replaced
    tx.step-decision
    tx.step-decided
    tx.step-cleanup))

;; Crash at every boundary, then recover: the complete old set before the
;; keep-new decision, the complete new set after it, never a mixture.
(define (crash-tests [root : (& str)]) : unit
  (for [k (iterator.range 0 9)]
    (let
      [step : i64 (array-ref step-names k)]
      [decided : bool (or (= step tx.step-decided) (= step tx.step-cleanup))]
      [count : i64
        (cond
          [(= step tx.step-pointer) 3]
          [(or (= step tx.step-journal) (= step tx.step-decision) decided) 1]
          [else 3])]
      (for [index (iterator.range 0 count)]
        (let
          [label : String
            (str_cat.str-cat
              "crash step "
              (string.int->string step)
              " index "
              (string.int->string index))]
          (fixture root)
          (expect-kind
            (commit-with root (& (three)) (fault-at step index Crash))
            "Interrupted"
            (& label))
          (let
            [recovered : String (recover-all root)]
            (expect
              (string.eq
                (& recovered)
                (if (and (= step tx.step-pointer) (= index 0))
                  "Unchanged"
                  "Recovered"))
              (& label)))
          (expect
            (if decided
              (new-set? root)
              (old-set? root))
            (& (str_cat.str-cat (& label) ": complete generation")))
          (expect (modes-kept? root) (& (str_cat.str-cat (& label) ": modes")))
          (expect (all-clean? root) (& (str_cat.str-cat (& label) ": clean")))
          (expect-kind
            (commit-with root (& (three)) tx.no-faults)
            (if decided
              "Stale"
              "Committed")
            (& (str_cat.str-cat (& label) ": later commit")))))))
  ;; A crash during recovery is itself recoverable.
  (fixture root)
  (expect-kind
    (commit-with root (& (three)) (fault-at tx.step-replaced 1 Crash))
    "Interrupted"
    "crash mid-cutover")
  (expect-kind
    (rtx.recover
      root
      "a"
      (fault-at tx.step-restore 0 Crash)
      tx.never-cancelled
      0)
    "Interrupted"
    "crash during recovery")
  (expect (string.eq (& (recover-all root)) "Recovered") "second recovery")
  (expect
    (and (old-set? root) (all-clean? root))
    "recovered after recovery crash"))

(define rollback-steps : (Array i64 4)
  (array tx.step-stage tx.step-backup tx.step-replace tx.step-replaced))

(define (rollback-tests [root : (& str)]) : unit
  (for [k (iterator.range 0 4)]
    (let
      [step : i64 (array-ref rollback-steps k)]
      (for [index (iterator.range 0 3)]
        (fixture root)
        (expect-kind
          (commit-with root (& (three)) (fault-at step index Fail))
          "RolledBack"
          "handled failure rolls back")
        (expect
          (and (old-set? root) (modes-kept? root) (all-clean? root))
          "rollback restores the complete old set"))))
  (fixture root)
  (expect-kind
    (commit-with root (& (three)) (fault-at tx.step-decision 0 Fail))
    "RolledBack"
    "decision failure rolls back")
  (expect
    (and (old-set? root) (all-clean? root))
    "decision failure keeps old set")
  ;; Once keep-new is renamed into place the commit stands.
  (fixture root)
  (expect-kind
    (commit-with root (& (three)) (fault-at tx.step-decided 0 Fail))
    "CleanupFailed"
    "decision flush failure keeps new")
  (expect (new-set? root) "decision flush failure leaves the new set")
  (expect
    (string.eq (& (recover-all root)) "Recovered")
    "keep-new after flush failure recovers")
  (expect
    (and (new-set? root) (modes-kept? root) (all-clean? root))
    "recovery keeps the new set"))

;; Edit a/y (destination 1) once a/x is already replaced: in place, or by
;; atomically replacing it with a new file holding the same bytes.
(define race-root : String
  "")
(define race-replace : bool
  false)

;; Atomically replace `to` with `from`.
(define (move! [from : (& str)] [to : (& str)]) : unit
  (cfg
    windows
    (match (fs.try-rename from to)
      [(OkIoUnit) unit]
      [(ErrIoUnit _) (io.panic "rewrite_tx: fixture rename failed")])
    (begin
      (run! "/bin/mv" from to "")
      unit)))

(define (race [step : i64] [index : i64]) : tx.Fault
  (when
    (and (= step tx.step-replace) (= index 1))
    (if race-replace
      (begin
        (write! (& race-root) "a/y.tmp" (& (array-ref originals 1)))
        (move!
          (& (child (& race-root) "a/y.tmp"))
          (& (child (& race-root) "a/y"))))
      (write! (& race-root) "a/y" "edited\n")))
  Continue)

;; A destination changed after admission is Stale at its cutover: the edit is
;; kept and every destination already replaced is restored.
(define (stale-cutover-tests [root : (& str)]) : unit
  (for [k (iterator.range 0 2)]
    (fixture root)
    (set! race-root (string.copy root))
    (set! race-replace (= k 1))
    (expect-kind
      (commit-with root (& (three)) race)
      "Stale"
      "concurrent edit at cutover")
    (expect
      (and
        (string.eq (& (read root "a/x")) (& (array-ref originals 0)))
        (string.eq
          (& (read root "a/y"))
          (&
            (if (= k 1)
              (string.copy (& (array-ref originals 1)))
              (string.copy "edited\n"))))
        (string.eq (& (read root "b/z")) (& (array-ref originals 2)))
        (mode? root "a/x" "755")
        (all-clean? root))
      "edit kept, replaced destinations restored")))

(define (tamper-tests [root : (& str)]) : unit
  ;; Contradictory destination: neither the old nor the new generation.
  (fixture root)
  (expect-kind
    (commit-with root (& (three)) (fault-at tx.step-replaced 0 Crash))
    "Interrupted"
    "crash before tamper")
  (write! root "a/x" "external\n")
  (expect-kind
    (rtx.recover root "a" tx.no-faults tx.never-cancelled 0)
    "RecoveryRequired"
    "contradictory destination fails closed")
  (expect
    (string.eq (& (read root "a/x")) "external\n")
    "fail closed touches nothing")
  ;; Damaged journal.
  (fixture root)
  (expect-kind
    (commit-with root (& (three)) (fault-at tx.step-replaced 0 Crash))
    "Interrupted"
    "crash before journal damage")
  (write! root ".tlrw.journal" "tlrw-journal-v1\ngarbage\n")
  (expect-kind
    (rtx.recover root "b" tx.no-faults tx.never-cancelled 0)
    "RecoveryRequired"
    "damaged journal fails closed")
  (expect-kind
    (commit-with
      root
      (& (one "b/z" (& (array-ref originals 2)) "q"))
      tx.no-faults)
    "RecoveryRequired"
    "orphan record blocks later writers"))

;; Writers while the test holds a/'s guard.
(define (held-guard-tests [root : (& str)]) : unit
  (expect-kind
    (commit-with root (& (three)) tx.no-faults)
    "Conflict"
    "concurrent writer refused")
  (let
    [deadline : i64
      (match (time.monotonic-ms)
        [(OkTimeMs ms) (+ ms 40)]
        [(ErrTimeMs _) 0])]
    (expect-kind
      (rtx.commit
        root
        (& (planned (& (three))))
        (& (three))
        tx.no-faults
        tx.never-cancelled
        deadline)
      "Conflict"
      "bounded wait times out")))

;; Hold a/'s guard around `held-guard-tests`; like every holder, unlink the
;; guard before releasing it.
(cfg
  (not windows)
  (define (hold-guard [root : (& str)]) : unit
    (with
      ([dir
          (lx.linux-rooted-open-root (& (child root "a")) tx.never-cancelled)
          lx.cleanup-linux-rooted-directory])
      (with
        ([guard
            (lx.linux-rooted-guard-acquire
              (& dir)
              ".tlrw.lock"
              tx.never-cancelled)
            lx.cleanup-linux-rooted-guard])
        (expect (lx.linux-rooted-guard-locked? (& guard)) "test holds guard")
        (held-guard-tests root)
        (expect
          (lx.linux-rooted-result-ok?
            (lx.linux-rooted-unlink-entry
              (& dir)
              ".tlrw.lock"
              tx.never-cancelled))
          "test unlinks its guard")))))

(cfg
  windows
  (define (hold-guard [root : (& str)]) : unit
    (with
      ([dir
          (win.open-root (& (child root "a")) tx.never-cancelled)
          win.drop-directory])
      (with
        ([guard
            (win.guard-acquire (& dir) ".tlrw.lock" 255 tx.never-cancelled)
            win.drop-guard])
        (expect
          (win.ok-outcome? (win.guard-status (& guard)).operation)
          "test holds guard")
        (held-guard-tests root)
        (expect
          (win.ok-outcome?
            (win.unlink-entry (& dir) ".tlrw.lock" tx.never-cancelled).operation)
          "test unlinks its guard")))))

(define (concurrency-tests [root : (& str)]) : unit
  (fixture root)
  (hold-guard root)
  (expect
    (and (old-set? root) (all-clean? root))
    "refused writer changes nothing")
  (expect-kind
    (commit-with root (& (three)) tx.no-faults)
    "Committed"
    "guard released")
  ;; An orphan touching a/ and b/ blocks a writer that overlaps only b/,
  ;; whose own coordinator differs, until recovery from b/ resolves it.
  (fixture root)
  (expect-kind
    (commit-with root (& (three)) (fault-at tx.step-replaced 2 Crash))
    "Interrupted"
    "orphan for overlap")
  (let
    [w : candidate_vec.Vec (one "b/z" (& (array-ref originals 2)) "w\n")]
    (expect-kind
      (commit-with root (& w) tx.no-faults)
      "RecoveryRequired"
      "overlap blocked")
    (expect-kind
      (rtx.recover root "b" tx.no-faults tx.never-cancelled 0)
      "Recovered"
      "recover from one parent")
    (expect
      (and (old-set? root) (all-clean? root))
      "overlap recovery restores old set")
    (expect-kind
      (commit-with root (& w) tx.no-faults)
      "Committed"
      "overlap proceeds")))

;; Symlinks need a privilege on Windows, so link refusals are tested on Linux.
(cfg
  (not windows)
  (define (link-tests [root : (& str)]) : unit
    (fixture root)
    (run! "/bin/ln" "-s" "x" (& (child root "a/link")))
    (expect-kind
      (commit-with
        root
        (& (one "a/link" (& (array-ref originals 0)) "z"))
        tx.no-faults)
      "Invalid"
      "symlink destination refused")
    (run! "/bin/ln" "-s" "a" (& (child root "s")))
    (expect-kind
      (commit-with
        root
        (& (one "s/x" (& (array-ref originals 0)) "z"))
        tx.no-faults)
      "Invalid"
      "symlinked parent refused")
    (run! "/bin/ln" (& (child root "a/y")) (& (child root "b/hard")) "")
    (expect-kind
      (commit-with
        root
        (& (one "a/y" (& (array-ref originals 1)) "z"))
        tx.no-faults)
      "Unsupported"
      "hard-linked destination refused")
    (expect (old-set? root) "link refusals change nothing")))

;; Set or clear attributes with attrib.exe, which wants backslashes.
(cfg
  windows
  (define (attrib! [flag : (& str)] [root : (& str)] [path : (& str)]) : unit
    (run!
      "C:\\Windows\\System32\\attrib.exe"
      flag
      (& (string.replace (child root path) "/" "\\"))
      "")
    unit))

;; The attribute mask of `dir`/`name` below `root`, observed through a rooted
;; snapshot; 0 when it cannot be opened.
(cfg
  windows
  (define (attributes [root : (& str)] [dir : (& str)] [name : (& str)]) : u32
    (with
      ([d
          (win.open-root (& (child root dir)) tx.never-cancelled)
          win.drop-directory])
      (with
        ([r (win.open-reader (& d) name 255 tx.never-cancelled) win.drop-reader])
        (win.source-attributes
          (& (win.source-snapshot (& r) tx.never-cancelled)))))))

(cfg
  windows
  (define (has? [mask : u32] [bit : u32]) : bool
    (= (bit-and mask bit) bit)))

;; A HIDDEN source keeps HIDDEN through a publish; a READONLY source is
;; refused at admission and left untouched.
(cfg
  windows
  (define (attribute-tests [root : (& str)]) : unit
    (fixture root)
    (attrib! "+h" root "a/x")
    (expect-kind
      (commit-with root (& (three)) tx.no-faults)
      "Committed"
      "hidden source commits")
    (expect
      (and
        (new-set? root)
        (has? (attributes root "a" "x") (cast 2 : u32))
        (not (has? (attributes root "a" "y") (cast 2 : u32)))
        (all-clean? root))
      "hidden kept")
    (attrib! "-h" root "a/x")
    (fixture root)
    (attrib! "+r" root "a/y")
    (expect
      (match (commit-with root (& (three)) tx.no-faults)
        [(Unsupported why) (string.eq (& why) "a/y: unsupported metadata")]
        [_ false])
      "read-only source refused with the admission diagnostic")
    (expect
      (and
        (old-set? root)
        (has? (attributes root "a" "y") (cast 1 : u32))
        (all-clean? root))
      "read-only source untouched")
    (attrib! "-r" root "a/y")))

(cfg
  windows
  (define (remove-fixture! [root : (& str)]) : unit
    (clear-files! root "a")
    (clear-files! root "b")
    (clear-files! root "")
    (for [dir (array "a" "b")]
      (match (fs.try-remove-dir-if-exists (& (child root dir)))
        [(OkIoUnit) unit]
        [(ErrIoUnit _) unit]))
    (match (fs.try-remove-dir-if-exists root)
      [(OkIoUnit) unit]
      [(ErrIoUnit _) unit])))

(cfg
  (not windows)
  (define (remove-fixture! [root : (& str)]) : unit
    (run! "/bin/rm" "-rf" root "")
    unit))

(define (run) : i64
  (plan-tests)
  (codec-tests)
  (let
    [root : String
      (match (fs.try-create-temp-dir-in (& (fs.current-dir)) "rewrite-tx")
        [(OkIoString path) path]
        [(ErrIoString _) (io.panic "rewrite_tx: temporary directory")])]
    (success-tests (& root))
    (crash-tests (& root))
    (rollback-tests (& root))
    (stale-cutover-tests (& root))
    (tamper-tests (& root))
    (concurrency-tests (& root))
    (cfg windows (attribute-tests (& root)) (link-tests (& root)))
    (remove-fixture! (& root)))
  failures)