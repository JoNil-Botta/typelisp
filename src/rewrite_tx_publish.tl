;; rewrite_tx_publish.tl - Publish caller-path changes through one rewrite
;; transaction and render its outcome for a tool.
;;
;; Caller paths are normalized lexically: empty and "." components are
;; dropped. The trusted root is their deepest common parent, opened by the
;; kernel as given, so every transaction path below it is plain. Mixed absolute
;; and relative paths, or a ".." below that root, are retried from the current
;; directory; a ".." that still remains is refused, never resolved lexically.
;; A tool calls `recover-inputs` on every input path before it reads them, so
;; a rerun finishes an earlier crash whichever files it still changes.
(import rewrite_tx_core as core)
(import stdlib.fs)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.str_cat_runtime as str_cat)
(import stdlib.time)
(import stdlib.vector)
(import (vector.vector core.Candidate core) as candidate_vec)
(import (vector.vector String) as string_vec)
(cfg (not windows) (import rewrite_tx_linux as linux))

;; Side-effect-free observation: no guard, stage, pointer or journal.
(cfg
  (not windows)
  (define (preflight
    [root : (& str)]
    [checked : (& checked-l core.Plan)]
    [candidates : (& candidates-l candidate_vec.Vec)]) : core.Outcome
    (linux.preflight root checked candidates)))

;; Commit the plan. Every refusal or handled failure leaves the complete old
;; set authoritative; Interrupted and RecoveryRequired leave a record that
;; `recover` resolves, and CleanupFailed after the decision keeps the new set.
(cfg
  (not windows)
  (define (commit
    [root : (& str)]
    [checked : (& checked-l core.Plan)]
    [candidates : (& candidates-l candidate_vec.Vec)]
    [fault : (-> i64 i64 core.Fault)]
    [cancel : (-> bool)]
    [deadline-ms : i64]) : core.Outcome
    (linux.commit root checked candidates fault cancel deadline-ms)))

;; Finish the transaction whose pointer lives in directory `path` (relative
;; to `root`): the complete old set under restore-old, the complete new set
;; under keep-new. Unchanged when no pointer is present.
(cfg
  (not windows)
  (define (recover
    [root : (& str)]
    [path : (& str)]
    [fault : (-> i64 i64 core.Fault)]
    [cancel : (-> bool)]
    [deadline-ms : i64]) : core.Outcome
    (linux.recover root path fault cancel deadline-ms)))

;; Levels from `dir` up to its pointer's coordinator; -1 without a pointer.
(cfg
  (not windows)
  (define (pending-levels [dir : (& str)]) : i64
    (linux.pending-levels dir)))

;; Windows: the same entry points refuse before any side effect.
(cfg
  windows
  (define (preflight
    [_root : (& str)]
    [_checked : (& checked-l core.Plan)]
    [_candidates : (& candidates-l candidate_vec.Vec)]) : core.Outcome
    (core.windows-unsupported)))

(cfg
  windows
  (define (commit
    [_root : (& str)]
    [_checked : (& checked-l core.Plan)]
    [_candidates : (& candidates-l candidate_vec.Vec)]
    [_fault : (-> i64 i64 core.Fault)]
    [_cancel : (-> bool)]
    [_deadline-ms : i64]) : core.Outcome
    (core.windows-unsupported)))

(cfg
  windows
  (define (recover
    [_root : (& str)]
    [_path : (& str)]
    [_fault : (-> i64 i64 core.Fault)]
    [_cancel : (-> bool)]
    [_deadline-ms : i64]) : core.Outcome
    (core.windows-unsupported)))

(cfg
  windows
  (define (pending-levels [_dir : (& str)]) : i64
    -1))

;; Guard waits share one absolute deadline this far ahead.
(define wait-ms : i64
  5000)

(define (absolute? [path : (& str)]) : bool
  (and (> (string.string-length path) 0) (= (string.char-at path 0) '/')))

;; End of the component that starts at `start`.
(define (component-end [path : (& str)] [start : i64]) : i64
  (let
    [slash : i64 (string.index-of-byte path start (cast '/' : u8))]
    (if (< slash 0)
      (string.string-length path)
      slash)))

;; `path` without its leading slash and empty or "." components.
(define (normalize [path : (& str)]) : String
  (let
    [out : String ""]
    [start : i64 0]
    (while (<= start (string.string-length path))
      (let
        [end : i64 (component-end path start)]
        (unless
          (or
            (= end start)
            (string.eq (string.substring-view path start (- end start)) "."))
          (let
            [part : String
              (string.copy (string.substring-view path start (- end start)))]
            (set!
              out
              (if (= (string.string-length (& out)) 0)
                part
                (str_cat.str-cat (& out) "/" (& part))))))
        (set! start (+ end 1))))
    out))

;; End offset of the last ".." component, 0 without one.
(define (dotdot-end [path : (& str)]) : i64
  (let
    [found : i64 0]
    [start : i64 0]
    (while (<= start (string.string-length path))
      (let
        [end : i64 (component-end path start)]
        (when
          (string.eq (string.substring-view path start (- end start)) "..")
          (set! found end))
        (set! start (+ end 1))))
    found))

(define (parent-length [path : (& str)]) : i64
  (let
    [cut : i64 0]
    [start : i64 0]
    (while (<= start (string.string-length path))
      (let
        [end : i64 (component-end path start)]
        (when (< end (string.string-length path)) (set! cut end))
        (set! start (+ end 1))))
    cut))

;; Absolute `rel` from `cwd`. getcwd names a physical directory, so a leading
;; ".." run is exactly its parent chain and may be resolved lexically.
(define (from-cwd [cwd : (& str)] [rel : (& str)]) : String
  (let
    [base : String (normalize cwd)]
    [keep : i64 (string.string-length (& base))]
    [start : i64 0]
    [len : i64 (string.string-length rel)]
    (while (and
      (> keep 0)
      (=
        (dotdot-end
          (string.substring-view rel start (- (component-end rel start) start)))
        2))
      (set! keep (parent-length (string.substring-view (& base) 0 keep)))
      (set! start (core.min len (+ (component-end rel start) 1))))
    (str_cat.str-cat
      "/"
      (string.substring-view (& base) 0 keep)
      "/"
      (string.substring-view rel start (- len start)))))

(defstruct Split
  (root String)
  (paths string_vec.Vec))

(defenum SplitResult
  (:must-use)
  (Ok Split)
  (Retry)
  (Err String))

(defenum RootedResult
  (:must-use)
  (Ok Split)
  (Err String))

;; Root `changes` at `cwd` when it is not empty; Retry asks for that.
(define (split [changes : (& changes-l candidate_vec.Vec)] [cwd : (& str)]) : SplitResult
  (let
    [view (candidate_vec.view changes)]
    [names : string_vec.Vec (string_vec.new)]
    [abs : bool false]
    [retry : bool (= (string.string-length cwd) 0)]
    (when (= (length view) 0) (return (Ok (Split "." (string_vec.new)))))
    (for [i (iterator.range 0 (length view))]
      (let
        [path (& (array-ref view i).path)]
        [given : String (normalize path)]
        (when
          (= (string.string-length (& given)) 0)
          (return (Err (string.copy path))))
        (let
          [full : String
            (if (or (absolute? path) retry)
              (string.copy path)
              (from-cwd cwd (& given)))]
          (when (and (> i 0) (!= (absolute? (& full)) abs)) (return Retry))
          (set! abs (absolute? (& full)))
          (string_vec.push-ref! (&mut names) (normalize (& full))))))
    (let
      [all (string_vec.view (& names))]
      [first (& (array-ref all 0))]
      [prefix : i64 (parent-length first)]
      (for [i (iterator.range 1 (length all))]
        (let
          [name (& (array-ref all i))]
          (set!
            prefix
            (core.min
              prefix
              (core.common-prefix
                (string.substring-view first 0 prefix)
                (string.substring-view name 0 (parent-length name)))))))
      (let
        [skip : i64
          (if (= prefix 0)
            0
            (+ prefix 1))]
        [rest : string_vec.Vec (string_vec.new)]
        (for [i (iterator.range 0 (length all))]
          (let
            [name (& (array-ref all i))]
            [tail
              (string.substring-view
                name
                skip
                (- (string.string-length name) skip))]
            (when
              (or (= (string.string-length tail) 0) (> (dotdot-end tail) 0))
              (return
                (if retry
                  Retry
                  (Err (string.copy (& (array-ref view i).path))))))
            (string_vec.push-ref! (&mut rest) (string.copy tail))))
        (Ok
          (Split
            (cond
              [abs (str_cat.str-cat "/" (string.substring-view first 0 prefix))]
              [(= prefix 0) "."]
              [else (string.copy (string.substring-view first 0 prefix))])
            rest))))))

;; Rewrite every change path relative to the returned root.
(define (rooted [changes : (&mut changes-l candidate_vec.Vec)]) : RootedResult
  (match (match (split changes "")
    [(Retry) (split changes (& (fs.current-dir)))]
    [(Ok parts) (SplitResult.Ok parts)]
    [(Err path) (SplitResult.Err path)])
    [(Ok parts)
      (let
        [paths (string_vec.view (& parts.paths))]
        [view (candidate_vec.view-mut changes)]
        (for [i (iterator.range 0 (length view))]
          (set! (array-ref view i).path (string.copy (& (array-ref paths i)))))
        (RootedResult.Ok parts))]
    [(Retry)
      (let
        [view (candidate_vec.view changes)]
        (RootedResult.Err (string.copy (& (array-ref view 0).path))))]
    [(Err path) (RootedResult.Err path)]))

;; A root-relative detail as the caller would name it.
(define (shown [root : (& str)] [detail : (& str)]) : String
  (cond
    [(string.eq detail ".") (string.copy root)]
    [(string.eq root ".") (string.copy detail)]
    [(string.eq root "/") (str_cat.str-cat "/" detail)]
    [else (str_cat.str-cat root "/" detail)]))

;; One line for each outcome that needs one; "" otherwise.
(define (message [tool : (& str)] [root : (& str)] [outcome : (& core.Outcome)]) : String
  (match outcome
    [(Stale p)
      (str_cat.str-cat
        tool
        ": "
        (shown root (& p))
        " changed since it was read; no file was written")]
    [(RolledBack why)
      (str_cat.str-cat
        tool
        ": rewrite under "
        root
        " rolled back, every file keeps its previous contents: "
        why)]
    [(Conflict p)
      (str_cat.str-cat
        tool
        ": another rewrite holds "
        (shown root (& p))
        "; no file was written")]
    [(RecoveryRequired p)
      (str_cat.str-cat
        tool
        ": an interrupted rewrite in "
        (shown root (& p))
        " could not be recovered; its records are kept and no file was written")]
    [(CleanupFailed p)
      (str_cat.str-cat
        tool
        ": files were written but rewrite records remain in "
        (shown root (& p)))]
    [(Invalid p)
      (if (string.eq (& p) (& core.limit-exceeded))
        (str_cat.str-cat
          tool
          ": more than "
          (string.int->string core.max-destinations)
          " files would change; no file was written, rewrite fewer files at a time")
        (str_cat.str-cat tool ": cannot rewrite " (shown root (& p))))]
    [(Unsupported why)
      (str_cat.str-cat tool ": cannot rewrite files under " root ": " why)]
    [(Interrupted)
      (str_cat.str-cat tool ": rewrite interrupted; run it again to recover")]
    [_ ""]))

;; Start of what follows prefix `cut` of `full`: past its slash, if any.
(define (tail-start [full : (& str)] [cut : i64]) : i64
  (if (or (= cut 0) (= cut (string.string-length full)))
    cut
    (+ cut 1)))

;; Prefix length of `full` above its last `levels` components, or -1 when it
;; has fewer or one of them is "..".
(define (levels-up [full : (& str)] [levels : i64]) : i64
  (let
    [cut : i64 (string.string-length full)]
    [left : i64 levels]
    (while (> left 0)
      (when (= cut 0) (return -1))
      (set! cut (parent-length (string.substring-view full 0 cut)))
      (set! left (- left 1)))
    (let
      [skip : i64 (tail-start full cut)]
      (if (>
        (dotdot-end
          (string.substring-view full skip (- (string.string-length full) skip)))
        0)
        -1
        cut))))

;; Recover the pointer in caller directory `dir` (normalized, `abs` when it
;; was absolute) whose coordinator is `levels` up. The root is the prefix of
;; `dir` above those levels, or of its physical absolute name when `dir` is
;; too short, so only components the interrupted commit walked are walked.
;; A failure is reported with the root it was resolved from.
(define (recover-dir
  [tool : (& str)]
  [dir : (& str)]
  [abs : bool]
  [levels : i64]
  [deadline : i64]
  [report : (-> bool String unit)]) : core.Outcome
  (let
    [cut : i64 (levels-up dir levels)]
    (if (or abs (>= cut 0))
      (let
        [skip : i64
          (if (< cut 0)
            0
            (tail-start dir cut))]
        [head : String
          (if (< cut 0)
            ""
            (string.copy (string.substring-view dir 0 cut)))]
        [root : String
          (cond
            [abs (str_cat.str-cat "/" (& head))]
            [(= cut 0) "."]
            [else head])]
        [got : core.Outcome
          (if (< cut 0)
            (RecoveryRequired
              (string.copy
                (string.substring-view
                  dir
                  skip
                  (- (string.string-length dir) skip))))
            (recover
              (& root)
              (string.substring-view
                dir
                skip
                (- (string.string-length dir) skip))
              core.no-faults
              core.never-cancelled
              deadline))]
        (match (& got)
          [(Recovered) unit]
          [(Unchanged) unit]
          [_ (report true (message tool (& root) (& got)))])
        got)
      (let
        [cwd : String (fs.current-dir)]
        (if (= (string.string-length (& cwd)) 0)
          (let
            [got : core.Outcome (RecoveryRequired (string.copy dir))]
            (report true (message tool "." (& got)))
            got)
          (recover-dir
            tool
            (& (normalize (& (from-cwd (& cwd) dir))))
            true
            levels
            deadline
            report))))))

;; Finish every interrupted rewrite whose pointer is in the directory of one
;; of `paths`, before the tool reads them: the files read are then the
;; complete old or new set, and no record lingers when nothing changes.
;; `report` receives each failure (true) and recovery note; the result is
;; Unchanged, Recovered or the reported failure.
(define (recover-inputs
  [tool : (& str)]
  [paths : (& paths-l string_vec.Vec)]
  [report : (-> bool String unit)]) : core.Outcome
  (let
    [seen : string_vec.Vec (string_vec.new)]
    [done : core.Outcome Unchanged]
    [deadline : i64
      (+
        wait-ms
        (match (time.monotonic-ms)
          [(OkTimeMs ms) ms]
          [(ErrTimeMs _) 0]))]
    (for [given (string_vec.view paths)]
      (let
        [abs : bool (absolute? (& given))]
        [full : String (normalize (& given))]
        [dir : String
          (string.copy
            (string.substring-view (& full) 0 (parent-length (& full))))]
        [opened : String
          (cond
            [abs (str_cat.str-cat "/" (& dir))]
            [(= (string.string-length (& dir)) 0) "."]
            [else (string.copy (& dir))])]
        (when
          (< (core.dir-index (& seen) (& opened)) 0)
          (string_vec.push-ref! (&mut seen) (string.copy (& opened)))
          (let
            [levels : i64 (pending-levels (& opened))]
            (when
              (>= levels 0)
              (let
                [got : core.Outcome
                  (recover-dir tool (& dir) abs levels deadline report)]
                (match (& got)
                  [(Recovered)
                    (report
                      false
                      (str_cat.str-cat
                        tool
                        ": finished an interrupted rewrite in "
                        (& opened)))
                    (set! done Recovered)]
                  [(Unchanged) unit]
                  [_ (return got)])))))))
    done))

;; Commit `changes` (caller paths with exact original bytes) as one
;; transaction; the caller has run `recover-inputs` on them first. `report`
;; receives every error (true); the result is Committed, Unchanged or the
;; failure that was reported.
(define (publish
  [tool : (& str)]
  [changes : (&mut changes-l candidate_vec.Vec)]
  [fault : (-> i64 i64 core.Fault)]
  [report : (-> bool String unit)]) : core.Outcome
  (match (rooted changes)
    [(Ok parts)
      (let
        [root (& parts.root)]
        [deadline : i64
          (+
            wait-ms
            (match (time.monotonic-ms)
              [(OkTimeMs ms) ms]
              [(ErrTimeMs _) 0]))]
        [done : core.Outcome
          (match (core.plan changes)
            [(Err why) why]
            [(Ok checked)
              (commit
                root
                (& checked)
                changes
                fault
                core.never-cancelled
                deadline)])]
        (let
          [line : String (message tool root (& done))]
          (when (> (string.string-length (& line)) 0) (report true line)))
        done)]
    [(Err path)
      (report
        true
        (str_cat.str-cat tool ": cannot rewrite " (& path) ": unsupported path"))
      (Invalid path)]))