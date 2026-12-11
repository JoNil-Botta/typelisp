;; Publishing changed files the way `typelisp fmt` does: root selection,
;; one multi-file commit, stale input of any size, rollback, crash then rerun recovery
;; with only the files that still differ, and no guard left behind.
(import rewrite_tx_core as tx)
(import rewrite_tx_publish as publish)
(import stdlib.byte_buf)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.iterator)
(cfg (not windows) (import stdlib.process))
(import stdlib.string)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.vector)
(import (vector.vector tx.Candidate core) as candidate_vec)
(import (vector.vector String) as string_vec)

(define failures : i64
  0)
(define errors : i64
  0)
(define notes : i64
  0)

(define (expect [ok : bool] [label : (& str)]) : unit
  (unless
    ok
    (io.print-format "c230 FAIL: {}\n" (string.copy label))
    (set! failures (+ failures 1))))

(define (report [error : bool] [_line : String]) : unit
  (if error
    (set! errors (+ errors 1))
    (set! notes (+ notes 1))))

(define (add!
  [v : (&mut candidate_vec.Vec)]
  [path : (& str)]
  [old : (& str)]
  [new : (& str)]) : unit
  (candidate_vec.push-ref!
    v
    (tx.Candidate (string.copy path) (string.copy old) (string.copy new))))

(define (pair [a : (& str)] [b : (& str)]) : candidate_vec.Vec
  (let
    [v : candidate_vec.Vec (candidate_vec.new)]
    (add! (&mut v) a "1" "2")
    (add! (&mut v) b "1" "2")
    v))

;; The root and rewritten paths, as "root|first|second", or "!" on refusal.
(define (rooted [a : (& str)] [b : (& str)]) : String
  (let
    [v : candidate_vec.Vec (pair a b)]
    (match (publish.rooted (&mut v))
      [(Ok parts)
        (let
          [view (candidate_vec.view (& v))]
          (str_cat.str-cat
            (& parts.root)
            "|"
            (& (array-ref view 0).path)
            "|"
            (& (array-ref view 1).path)))]
      [_ "!"])))

(define (expect-rooted [a : (& str)] [b : (& str)] [want : (& str)]) : unit
  (let
    [got : String (rooted a b)]
    (unless
      (string.eq (& got) want)
      (io.print-format
        "c230 rooted {} {}: {}\n"
        (string.copy a)
        (string.copy b)
        got))
    (expect (string.eq (& got) want) want)))

(define (root-tests [cwd : (& str)]) : unit
  (expect-rooted "src/a.tl" "./src//b/c.tl" "src|a.tl|b/c.tl")
  (expect-rooted "../x/a.tl" "../y/b.tl" "..|x/a.tl|y/b.tl")
  (expect-rooted "/t/a/x" "/t/b/y" "/t|a/x|b/y")
  (expect-rooted "a/../b/x" "a/../c/y" "a/..|b/x|c/y")
  (let
    [here : String (publish.normalize cwd)]
    [lead : String (publish.anchor (& (publish.slashed cwd)))]
    ;; On Windows "/abs" and the working directory's drive are other anchors.
    (expect-rooted
      "/abs/x"
      "rel/y"
      (&
        (cfg
          windows
          (string.copy "!")
          (str_cat.str-cat "/|abs/x|" (& here) "/rel/y"))))
    (expect-rooted
      "../p/x"
      "q/y"
      (&
        (let
          [cut : i64 (publish.parent-length (& here))]
          (str_cat.str-cat
            (& lead)
            (string.substring-view (& here) 0 cut)
            "|p/x|"
            (string.substring-view
              (& here)
              (+ cut 1)
              (- (string.string-length (& here)) (+ cut 1)))
            "/q/y")))))
  (expect-rooted "a/x" "a/link/../y" "!")
  (expect-rooted "a/x" "" "!")
  (cfg windows (windows-root-tests) unit))

;; Backslashes separate, drives (of either case) and UNC shares anchor, and
;; device paths and two drives are refused.
(cfg
  windows
  (define (windows-root-tests) : unit
    (expect-rooted "src\\a.tl" "src\\b\\c.tl" "src|a.tl|b/c.tl")
    (expect-rooted "C:\\t\\a\\x" "C:/t/b/y" "C:/t|a/x|b/y")
    (expect-rooted "c:\\t\\a\\x" "C:/t/b/y" "C:/t|a/x|b/y")
    (expect-rooted "C:/t/x" "D:/t/y" "!")
    (expect-rooted "//?/C:/t/x" "//?/C:/t/y" "!")
    (expect-rooted
      "\\\\srv\\share\\a\\x"
      "//srv/share/b/y"
      "//srv/share|a/x|b/y")))

(define (path [root : (& str)] [name : (& str)]) : String
  (str_cat.str-cat root "/" name))

(define (write! [root : (& str)] [name : (& str)] [text : (& str)]) : unit
  (match (io.try-write-file (& (path root name)) (byte_buf.str-as-bytes text))
    [(OkIoUnit) unit]
    [(ErrIoUnit _) (io.panic "c230: fixture write failed")]))

(define (read [root : (& str)] [name : (& str)]) : String
  (match (io.try-read-file (& (path root name)))
    [(OkIoBytes buf) (byte_buf.to-string buf)]
    [(ErrIoBytes _) "<missing>"]))

;; No rewrite record, guard included, remains in root, a, b or c.
(define (clean? [root : (& str)]) : bool
  (not
    (or
      (string.contains (& (fs.read-dir (path root "a"))) ".tlrw")
      (string.contains (& (fs.read-dir (path root "b"))) ".tlrw")
      (string.contains (& (fs.read-dir (path root "c"))) ".tlrw")
      (string.contains (& (fs.read-dir (string.copy root))) ".tlrw"))))

;; root/a/x.tl and root/b/y.tl hold "old\n"; the changes make them "new\n".
(define (fixture [root : (& str)]) : candidate_vec.Vec
  (write! root "a/x.tl" "old\n")
  (write! root "b/y.tl" "old\n")
  (let
    [v : candidate_vec.Vec (candidate_vec.new)]
    (add! (&mut v) (& (path root "b/y.tl")) "old\n" "new\n")
    (add! (&mut v) (& (path root "./a/x.tl")) "old\n" "new\n")
    v))

(define (contents? [root : (& str)] [want : (& str)]) : bool
  (and
    (string.eq (& (read root "a/x.tl")) want)
    (string.eq (& (read root "b/y.tl")) want)))

(define (kind [outcome : (& tx.Outcome)]) : String
  (match outcome
    [(Unchanged) "Unchanged"]
    [(Committed) "Committed"]
    [(Stale _) "Stale"]
    [(RolledBack _) "RolledBack"]
    [(Interrupted) "Interrupted"]
    [(Invalid _) "Invalid"]
    [_ "other"]))

(define (run [v : (&mut candidate_vec.Vec)] [fault : (-> i64 i64 tx.Fault)]) : String
  (set! errors 0)
  (set! notes 0)
  (let
    [outcome : tx.Outcome (publish.publish "fmt" v fault report)]
    (kind (& outcome))))

(define (fault-at [step : i64] [index : i64] [action : tx.Fault]) : (->
    i64
    i64
    tx.Fault)
  (lambda ([s : i64] [i : i64]) : tx.Fault
    (if (and (= s step) (= i index))
      action
      Continue)))

;; A source above the 4 MiB record bound is compared whole: an edit of its last
;; byte is stale, and the bytes that were read commit.
(define (large-tests [root : (& str)]) : unit
  (let
    [old : String
      "; a comment line of a large source file, 64 bytes with newline.\n"]
    (while (<= (string.string-length (& old)) tx.max-record-bytes)
      (set! old (str_cat.str-cat (& old) (& old))))
    (let
      [new : String (str_cat.str-cat (& old) "new\n")]
      [v : candidate_vec.Vec (candidate_vec.new)]
      [again : candidate_vec.Vec (candidate_vec.new)]
      [edited : String
        (str_cat.str-cat
          (string.substring-view (& old) 0 (- (string.string-length (& old)) 1))
          " ")]
      (add! (&mut v) (& (path root "a/x.tl")) (& old) (& new))
      (add! (&mut again) (& (path root "a/x.tl")) (& old) (& new))
      (write! root "a/x.tl" (& edited))
      (expect
        (and
          (string.eq (& (run (&mut v) tx.no-faults)) "Stale")
          (string.eq (& (read root "a/x.tl")) (& edited))
          (clean? root))
        "large stale input refused")
      (write! root "a/x.tl" (& old))
      (expect
        (and
          (string.eq (& (run (&mut again) tx.no-faults)) "Committed")
          (string.eq (& (read root "a/x.tl")) (& new))
          (clean? root))
        "large commit"))))

(define (publish-tests [root : (& str)]) : unit
  (expect
    (and
      (= (fs.mkdir-status (& (path root "a"))) 0)
      (= (fs.mkdir-status (& (path root "b"))) 0)
      (= (fs.mkdir-status (& (path root "c"))) 0))
    "fixture directories")
  (let
    [v : candidate_vec.Vec (fixture root)]
    (expect
      (string.eq (& (run (&mut v) tx.no-faults)) "Committed")
      "multi-file commit")
    (expect
      (and (contents? root "new\n") (clean? root))
      "both files new, records gone")
    (expect (= errors 0) "commit reports nothing"))
  (let
    [v : candidate_vec.Vec (candidate_vec.new)]
    (write! root "a/x.tl" "same\n")
    (add! (&mut v) (& (path root "a/x.tl")) "same\n" "same\n")
    (expect
      (string.eq (& (run (&mut v) tx.no-faults)) "Unchanged")
      "unchanged no-op"))
  (let
    [v : candidate_vec.Vec (fixture root)]
    (write! root "a/x.tl" "edited\n")
    (expect (string.eq (& (run (&mut v) tx.no-faults)) "Stale") "stale input")
    (expect
      (and
        (string.eq (& (read root "a/x.tl")) "edited\n")
        (string.eq (& (read root "b/y.tl")) "old\n")
        (clean? root)
        (= errors 1))
      "stale writes nothing and reports once"))
  (let
    [v : candidate_vec.Vec (fixture root)]
    (expect
      (string.eq
        (& (run (&mut v) (fault-at tx.step-replace 1 Fail)))
        "RolledBack")
      "failed cutover")
    (expect
      (and (contents? root "old\n") (clean? root) (= errors 1))
      "rollback keeps every old file"))
  (large-tests root)
  (crash-tests root)
  ;; A backslash separates components on Windows and is refused elsewhere.
  (let
    [v : candidate_vec.Vec (candidate_vec.new)]
    (write! root "a/x.tl" "old\n")
    (add! (&mut v) (& (path root "a\\x.tl")) "old\n" "new\n")
    (cfg
      windows
      (expect
        (and
          (string.eq (& (run (&mut v) tx.no-faults)) "Committed")
          (string.eq (& (read root "a/x.tl")) "new\n")
          (clean? root))
        "backslash separates")
      (expect
        (and (string.eq (& (run (&mut v) tx.no-faults)) "Invalid") (= errors 1))
        "unsupported name refused")))
  (let
    [v : candidate_vec.Vec (candidate_vec.new)]
    (for [i (iterator.range 0 (+ tx.max-destinations 1))]
      (add!
        (&mut v)
        (& (path root (& (str_cat.str-cat "a/f" (string.int->string i) ".tl"))))
        "old\n"
        "new\n"))
    (expect
      (and (string.eq (& (run (&mut v) tx.no-faults)) "Invalid") (= errors 1))
      "destination limit refused with one message"))
  ;; Repeats of one change are one destination, not one per repeat.
  (let
    [v : candidate_vec.Vec (candidate_vec.new)]
    (write! root "a/x.tl" "old\n")
    (for [_ (iterator.range 0 (+ tx.max-destinations 1))]
      (add! (&mut v) (& (path root "a/x.tl")) "old\n" "new\n"))
    (expect
      (and
        (string.eq (& (run (&mut v) tx.no-faults)) "Committed")
        (string.eq (& (read root "a/x.tl")) "new\n")
        (clean? root))
      "repeated change commits once")))

;; What fmt does with `names` below `root` whose formatting is `want`:
;; recover every input, then propose only files whose bytes still differ.
(define (rerun [root : (& str)] [names : (& (Slice String))] [want : (& str)]) : String
  (set! errors 0)
  (set! notes 0)
  (let
    [paths : string_vec.Vec (string_vec.new)]
    [v : candidate_vec.Vec (candidate_vec.new)]
    (for [i (iterator.range 0 (length names))]
      (string_vec.push-ref! (&mut paths) (path root (& (array-ref names i)))))
    (let
      [recovered : tx.Outcome (publish.recover-inputs "fmt" (& paths) report)]
      (match (& recovered)
        [(Unchanged) unit]
        [(Recovered) unit]
        [_ (return (kind (& recovered)))]))
    (for [i (iterator.range 0 (length names))]
      (let
        [now : String (read root (& (array-ref names i)))]
        (unless
          (string.eq (& now) want)
          (add! (&mut v) (& (path root (& (array-ref names i)))) (& now) want))))
    (kind (& (publish.publish "fmt" (&mut v) tx.no-faults report)))))

;; Every name holds "old\n"; a commit that crashes at `step` 0 makes them "new\n".
(define (crash! [root : (& str)] [names : (& (Slice String))] [step : i64]) : unit
  (let
    [v : candidate_vec.Vec (candidate_vec.new)]
    (for [i (iterator.range 0 (length names))]
      (write! root (& (array-ref names i)) "old\n")
      (add! (&mut v) (& (path root (& (array-ref names i)))) "old\n" "new\n"))
    (expect
      (string.eq (& (run (&mut v) (fault-at step 0 Crash))) "Interrupted")
      "crash mid commit")))

(define (holds? [root : (& str)] [names : (& (Slice String))] [want : (& str)]) : bool
  (let
    [ok : bool true]
    (for [i (iterator.range 0 (length names))]
      (unless
        (string.eq (& (read root (& (array-ref names i)))) want)
        (set! ok false)))
    ok))

;; A rerun finishes the crash whichever files it still changes, from the
;; caller paths given, absolute or relative to the working directory.
(define (crash-tests [root : (& str)]) : unit
  (let
    [two : (Array String 2) (array "b/y.tl" "a/x.tl")]
    [three : (Array String 3) (array "a/x.tl" "b/y.tl" "c/z.tl")]
    [nested : (Array String 2) (array "a/s/w.tl" "a/x.tl")]
    [here : String (publish.normalize (& (fs.current-dir)))]
    [full : String (publish.normalize root)]
    [rel : String
      (string.copy
        (string.substring-view
          (& full)
          (+ (string.string-length (& here)) 1)
          (-
            (string.string-length (& full))
            (+ (string.string-length (& here)) 1))))]
    ;; a/x.tl was replaced before the crash; only b/y.tl still differs.
    (crash! root (& two) tx.step-replaced)
    (expect
      (string.eq (& (read root "a/x.tl")) "new\n")
      "crash left a/x.tl replaced")
    (expect
      (string.eq (& (rerun root (& two) "new\n")) "Committed")
      "rerun recovers then commits")
    (expect
      (and (holds? root (& two) "new\n") (clean? root) (= notes 1) (= errors 0))
      "rerun notes the recovery")
    ;; Three directories, named relative to the working directory.
    (crash! root (& three) tx.step-replaced)
    (expect
      (string.eq (& (rerun (& rel) (& three) "new\n")) "Committed")
      "three-directory rerun commits")
    (expect
      (and (holds? root (& three) "new\n") (clean? root) (= errors 0))
      "three-directory rerun leaves every file new")
    ;; The coordinator a/ is itself an input directory: its pointer names no
    ;; level above it.
    (expect (= (fs.mkdir-status (& (path root "a/s"))) 0) "nested directory")
    (crash! root (& nested) tx.step-replaced)
    (expect
      (string.eq (& (rerun root (& nested) "new\n")) "Committed")
      "coordinator-input rerun commits")
    (expect
      (and
        (holds? root (& nested) "new\n")
        (clean? root)
        (not (string.contains (& (fs.read-dir (path root "a/s"))) ".tlrw"))
        (= errors 0))
      "coordinator-input rerun leaves every file new")
    ;; Crash after the journal is gone: the rerun changes no file but still
    ;; removes the records of every input directory and the coordinator.
    (crash! root (& two) tx.step-cleanup)
    (expect
      (string.eq (& (rerun root (& two) "new\n")) "Unchanged")
      "rerun with nothing to change")
    (expect
      (and (holds? root (& two) "new\n") (clean? root) (> notes 0) (= errors 0))
      "nothing-changed rerun removes the records")))

(cfg
  (not windows)
  (define (remove-tree! [root : (& str)]) : unit
    (match (process.output
      (process.command
        "/bin/rm"
        (process.args-cons
          "-rf"
          (process.args-cons (string.copy root) (process.args-empty)))))
      [(OkProcessOutput _) unit]
      [(ErrProcessOutput _) (io.panic "c230: cleanup")])))

;; Remove `dir` and everything below it; no link is created under it.
(cfg
  windows
  (define (remove-tree! [dir : (& str)]) : unit
    (let
      [listing : String (fs.read-dir (string.copy dir))]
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
            (let
              [entry : String (path dir (& name))]
              (match (fs.try-remove-file-if-exists (& entry))
                [(OkIoUnit) unit]
                [(ErrIoUnit _) (remove-tree! (& entry))])))
          (set! start (+ stop 1))))
      (match (fs.try-remove-dir-if-exists dir)
        [(OkIoUnit) unit]
        [(ErrIoUnit _) (io.panic "c230: cleanup")]))))

(define (main) : i64
  (let
    [cwd : String (fs.current-dir)]
    [root : String
      (match (fs.try-create-temp-dir-in (& cwd) "c230-fmt-tx")
        [(OkIoString dir) dir]
        [(ErrIoString _) (io.panic "c230: temporary directory")])]
    (root-tests (& cwd))
    (publish-tests (& root))
    (remove-tree! (& root))
    (if (= failures 0)
      42
      1)))