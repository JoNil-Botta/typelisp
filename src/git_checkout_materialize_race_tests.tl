;; Replacement races against the checkout writer's live rooted handles.
;;
;; The writer consults its cancellation callback before every rooted host
;; step, at entry boundaries, after lookup and after closing the root. The
;; sweep's callback swaps one stage slot at the Nth call (single) or at every
;; call from the Nth (repeated), so each create, open, write, mode and close
;; boundary sees an ordinary rename-based substitution. File flushes stay
;; off, so no flush boundary is swept: a flushed sweep costs seconds of fsync.
;; Substitutes are a link to an outside directory (a junction on Windows), a
;; link to the outside sentinel file (Linux), an ordinary decoy directory and
;; a decoy file.
(import git_checkout_materialize_core as stage)
(import git_checkout_materialize_tests as suite)
(import git_checkout_plan_core as plan)
(import stdlib.byte_buf as bytes)
(import stdlib.fs)
(import stdlib.fs_rooted as rooted)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.process)
(import stdlib.string)
(import stdlib.thread)
(import stdlib.time)
(import stdlib.vector)
(import (thread.handle i64) as worker)
(import (vector.vector String) as svec)

;; Slots are the stage root, `a`, `a/e`, `a/run` and `z`.
(define slot-count : i64
  5)

(define (slot-name [slot : i64]) : String
  (cond
    [(= slot 1) "a"]
    [(= slot 2) "a/e"]
    [(= slot 3) "a/run"]
    [(= slot 4) "z"]
    [else ""]))

(define (slot-entry [slot : i64]) : i64
  (- slot 1))

(define (slot-create? [slot : i64] [operation : stage.Operation]) : bool
  (match operation
    [(OpenRoot) (= slot 0)]
    [(CreateDirectory) (or (= slot 1) (= slot 2))]
    [(CreateFile) (or (= slot 3) (= slot 4))]
    [_ false]))

;; Substitute homes beside the stages.
(define (substitute-name [kind : i64]) : String
  (cond
    [(= kind 0) "link-dir"]
    [(= kind 1) "link-file"]
    [(= kind 2) "decoy-dir"]
    [else "decoy-file"]))

;; Windows creates an unprivileged junction only; file symlinks need a
;; privilege, so the Windows sweep has no file-link substitute.
(define (substitute-supported? [kind : i64]) : bool
  (or (not (= kind 1)) (cfg windows false true)))

;; The file link targets the outside sentinel through the file slots and the
;; stage root; the directory slots already see the directory link.
(define (substitute-applies? [slot : i64] [kind : i64]) : bool
  (cond
    [(not (substitute-supported? kind)) false]
    ;; An existing ordinary directory is a valid caller stage root.
    [(= kind 2) (not (= slot 0))]
    [(= kind 1) (or (= slot 0) (>= slot 3))]
    [else true]))

;; Swap state. Only the sweep's callback or the race worker mutates it while
;; the writer runs; the driver restores and checks it afterwards.
(define swap-calls : i64
  0)
(define swap-trigger : i64
  0)
(define swap-repeat : bool
  false)
(define swap-slot : String
  "")
(define swap-held : String
  "")
(define swap-home : String
  "")
(define swap-sub-in : bool
  false)
(define swap-real-held : bool
  false)
(define swap-performed : i64
  0)
(define swap-planted : i64
  0)
(define swap-live : i64
  0)
(define swap-refused : i64
  0)
(define swap-stage : String
  "")
(define swap-index : i64
  0)
(define swap-windowed : i64
  0)

;; The clean runs record, per callback call, the mask of slots whose handle
;; the writer holds. A live swap counts toward a slot's liveness only inside
;; that slot's own window, never at a boundary after its handle closed. The
;; callback runs inside the writer's scratch scopes, so the records live in a
;; fixed array allocated before the run and written by index, never grown.
(define open-capacity : i64
  4096)
(define swap-open : (__tl_dyn-array i64)
  (__tl_make-array i64 0))
(define observed-baseline : i64
  0)
(define observed-mask : i64
  0)
(define observed-next : i64
  0)

(define (slot-bit [slot : i64]) : i64
  (shl 1 slot))

(define (open-count [mask : i64]) : i64
  (let
    [count : i64 0]
    (for [slot (iterator.range 0 slot-count)]
      (when (> (bit-and mask (slot-bit slot)) 0) (+= count 1)))
    count))

;; Slots open in plan order and close innermost first.
(define (close-latest [mask : i64]) : i64
  (let
    [slot : i64 (- slot-count 1)]
    (while (= (bit-and mask (slot-bit slot)) 0)
      (set! slot (- slot 1)))
    (- mask (slot-bit slot))))

(define (planned-length [slot : i64]) : i64
  (if (= slot 3)
    4
    12))

;; Linux counts the process's open descriptors: the descriptor depth above
;; the first call names the open slots. Windows has no descriptor listing;
;; a file slot that exists without its planned bytes is open, because only
;; the writer's handle fills it. Windows directory slots record no window.
(define (observe-open) : i64
  (cfg
    windows
    (let
      [mask : i64 0]
      (for [slot (iterator.range 3 slot-count)]
        (let
          [path : String (suite.child (& swap-stage) (& (slot-name slot)))]
          (when
            (and
              (exists? (& path))
              (< (fs.file-size (& path)) (planned-length slot)))
            (set! mask (bit-or mask (slot-bit slot))))))
      mask)
    (let
      [descriptors : i64 (entry-count "/proc/self/fd")]
      (when (= swap-calls 1) (set! observed-baseline descriptors))
      (let
        [depth : i64 (- descriptors observed-baseline)]
        (while (> (open-count observed-mask) depth)
          (set! observed-mask (close-latest observed-mask)))
        (when
          (> depth (open-count observed-mask))
          (suite.require
            (and
              (= depth (+ (open-count observed-mask) 1))
              (< observed-next slot-count))
            "one slot handle issued between calls")
          (set! observed-mask (bit-or observed-mask (slot-bit observed-next)))
          (+= observed-next 1))
        observed-mask))))

(define (record-open! [mask : i64]) : unit
  (suite.require (< swap-calls open-capacity) "open-window records exhausted")
  (set! (array-ref swap-open (- swap-calls 1)) mask))

(define (open-at [call : i64]) : i64
  (if (and (>= call 1) (<= call (array-length swap-open)))
    (array-ref swap-open (- call 1))
    0))

(define (exists? [path : (& str)]) : bool
  (match (fs.try-file-kind-no-follow path)
    [(OkFsFileKind _) true]
    [_ false]))

(define (renamed? [source : (& str)] [destination : (& str)]) : bool
  (= (fs.rename-status source destination) 0))

;; Toggle the slot between its live object and the substitute. Windows may
;; refuse to move a directory while a descendant is open; that swap is
;; counted as refused and the state is left unchanged.
(define (swap!) : unit
  (cond
    [swap-sub-in
      (if (renamed? (& swap-slot) (& swap-home))
        (begin
          (set! swap-sub-in false)
          (+= swap-performed 1)
          (when
            swap-real-held
            (if (renamed? (& swap-held) (& swap-slot))
              (set! swap-real-held false)
              (+= swap-refused 1))))
        (+= swap-refused 1))]
    [swap-real-held
      ;; A live object is held and its slot is empty: plant again.
      (when
        (renamed? (& swap-home) (& swap-slot))
        (set! swap-sub-in true)
        (+= swap-performed 1))]
    [(exists? (& swap-slot))
      (if (renamed? (& swap-slot) (& swap-held))
        (begin
          (set! swap-real-held true)
          (suite.require
            (renamed? (& swap-home) (& swap-slot))
            "substitute live slot")
          (set! swap-sub-in true)
          (+= swap-performed 1)
          (+= swap-live 1)
          (when
            (> (bit-and (open-at swap-calls) (slot-bit swap-index)) 0)
            (+= swap-windowed 1)))
        (+= swap-refused 1))]
    ;; The slot's parent may not exist yet; such a call performs no swap.
    [(renamed? (& swap-home) (& swap-slot))
      (set! swap-sub-in true)
      (+= swap-performed 1)
      (+= swap-planted 1)]
    [else unit]))

(define (swapping-cancel) : bool
  (+= swap-calls 1)
  (when (= swap-trigger 0) (record-open! (observe-open)))
  (when
    (and
      (> swap-trigger 0)
      (or
        (= swap-calls swap-trigger)
        (and swap-repeat (> swap-calls swap-trigger))))
    (swap!))
  false)

(define (arm!
  [stage : String]
  [index : i64]
  [slot : String]
  [held : String]
  [home : String]
  [trigger : i64]
  [repeat : bool]) : unit
  (set! swap-calls 0)
  (set! swap-stage stage)
  (set! swap-index index)
  (set! swap-windowed 0)
  (set! swap-trigger trigger)
  (set! swap-repeat repeat)
  (set! swap-slot slot)
  (set! swap-held held)
  (set! swap-home home)
  (set! swap-sub-in false)
  (set! swap-real-held false)
  (set! swap-performed 0)
  (set! swap-planted 0)
  (set! swap-live 0)
  (set! swap-refused 0))

;; Every handle of the writer is closed after it returns. A hosted Windows
;; scanner may still hold a fresh object briefly, so restoration retries a
;; bounded number of times before it fails.
(define (renamed-eventually? [source : (& str)] [destination : (& str)]) : bool
  (let
    [attempts : i64 0]
    [done : bool (renamed? source destination)]
    (while (and (not done) (< attempts 20))
      (match (time.sleep-ms 10)
        [(time.OkTimeUnit) unit]
        [(time.ErrTimeUnit _) (io.panic "restore delay")])
      (+= attempts 1)
      (set! done (renamed? source destination)))
    done))

(define (restore!) : unit
  (when
    swap-sub-in
    (suite.require
      (renamed-eventually? (& swap-slot) (& swap-home))
      "withdraw substitute")
    (set! swap-sub-in false))
  (when
    swap-real-held
    (suite.require
      (renamed-eventually? (& swap-held) (& swap-slot))
      "restore live object")
    (set! swap-real-held false)))

(define (entry-count [path : (& str)]) : i64
  (match (fs.try-read-dir path)
    [(OkIoStringVector entries) (svec.len (& entries.items))]
    [_ -1]))

;; Nothing reached the outside directory, and every substitute is unchanged.
(define (check-contained [parent : (& str)]) : unit
  (let
    [outside (suite.child parent "outside")]
    (suite.require (= (entry-count (& outside)) 1) "outside directory changed")
    (suite.check-file (& (suite.child (& outside) "sentinel")) "outside" false)
    (suite.require
      (= (entry-count (& (suite.child parent "decoy-dir"))) 0)
      "decoy directory received entries")
    (suite.check-file (& (suite.child parent "decoy-file")) "decoy" false)
    (for [kind (iterator.range 0 2)]
      (when
        (substitute-supported? kind)
        (suite.require
          (exists? (& (suite.child parent (& (substitute-name kind)))))
          "link substitute replaced")))
    (suite.require
      (not (exists? (& (suite.child parent "held"))))
      "held object restored")))

;; The live tree holds exactly the planned bytes.
(define (check-staged [path : (& str)]) : unit
  (match (fs.try-file-kind-no-follow (& (suite.child path "a/e")))
    [(OkFsFileKind kind)
      (suite.require (fs.file-kind-directory? kind) "staged directory")]
    [_ (io.panic "missing staged directory")])
  (suite.check-file (& (suite.child path "a/run")) "run\n" true)
  (check-root-file path))

(define (check-root-file [path : (& str)]) : unit
  (let
    [binary (suite.decode-hex "68656c6c6f00776f726c640a")]
    [expected (bytes.bytes-to-string (bytes.as-bytes (& binary)))]
    (suite.check-file (& (suite.child path "z")) (& expected) false)))

(define (outcome-code [outcome : rooted.Outcome]) : i64
  (match outcome
    [(Ok) 0]
    [(InvalidComponent) 1]
    [(InvalidUtf8 offset) (+ 1000 offset)]
    [(NameTooLong) 3]
    [(NotFound) 4]
    [(AlreadyExists) 5]
    [(UnsafeResolution) 6]
    [(WrongKind) 7]
    [(PermissionDenied) 8]
    [(Unsupported) 9]
    [(IoFailure) 10]
    [(Cancelled) 11]
    [(LengthMismatch) 12]
    [(WriteFailure) 13]
    [(ModeFailure) 14]
    [(FlushFailure) 15]
    [(CloseFailure) 16]
    [(Closed) 17]
    [(SharingViolation) 18]
    [(ReadOnly) 19]))

;; A failed create or open either closed its handle or never issued one.
(define (close-clean? [close : rooted.Outcome]) : bool
  (match close
    [(Ok) true]
    [(Closed) true]
    [_ false]))

;; A stable failure names the substituted slot's own exclusive create or
;; open, with a failed operation and no failed close. Returns 0 for
;; success, otherwise the failed outcome's code.
(define (outcome-signature [result : (stage.Result checked)] [slot : i64]) : i64
  (match result
    [(Ok _) 0]
    [(Err (Filesystem index operation status))
      (suite.require
        (and
          (= index (slot-entry slot))
          (slot-create? slot operation)
          (not (rooted.ok? status.operation))
          (close-clean? status.close))
        "substitution failed outside its own exclusive create")
      (outcome-code status.operation)]
    [_ (io.panic "substitution produced a non-filesystem failure")]))

;; Linux creates a directory with mkdirat and then reacquires the name with
;; the complete rooted openat2 policy. An ordinary directory renamed into the
;; slot inside that window is adopted: it is inside the stage when the handle
;; is issued, so the planned children land in it and the empty created
;; directory stays behind. Only `a` has children that show the adoption.
(define (adopted-decoy?
  [parent : (& str)]
  [path : (& str)]
  [slot : i64]
  [kind : i64]
  [signature : i64]) : bool
  (let
    [decoy (suite.child parent "decoy-dir")]
    (if (or (not (= kind 2)) (= (entry-count (& decoy)) 0))
      false
      (begin
        (suite.require
          (and (= slot 1) (= signature 0) (= (entry-count (& decoy)) 2))
          "decoy directory received entries")
        (suite.check-file (& (suite.child (& decoy) "run")) "run\n" true)
        (suite.require-io
          (fs.try-remove-file (& (suite.child (& decoy) "run"))))
        (suite.require-io (fs.try-remove-dir (& (suite.child (& decoy) "e"))))
        (suite.require
          (= (entry-count (& (suite.child path "a"))) 0)
          "created directory left empty")
        (check-root-file path)
        true))))

(defstruct Case
  (signature i64)
  (performed i64)
  (planted i64)
  (live i64)
  (refused i64)
  (windowed i64)
  (first-planted bool)
  (adopted bool))

(define (run-case
  [parent : (& str)]
  [checked : (& checked plan.Plan)]
  [slot : i64]
  [kind : i64]
  [trigger : i64]
  [repeat : bool]) : Case
  (let
    [path : String (suite.temp parent "race")]
    [slot-path : String
      (if (= slot 0)
        (string.copy (& path))
        (suite.child (& path) (& (slot-name slot))))]
    (arm!
      (string.copy (& path))
      slot
      slot-path
      (suite.child parent "held")
      (suite.child parent (& (substitute-name kind)))
      trigger
      repeat)
    (let
      [result : (stage.Result checked)
        (stage.materialize
          checked
          (& path)
          suite.record-lookup
          swapping-cancel
          (stage.Options false))]
      [signature : i64 (outcome-signature result slot)]
      [outcome : Case
        (Case
          signature
          swap-performed
          swap-planted
          swap-live
          swap-refused
          swap-windowed
          (and (> swap-planted 0) (= swap-live 0) (= swap-performed 1))
          false)]
      ;; Linux renames an open file or directory freely.
      (cfg
        windows
        unit
        (suite.require (= swap-refused 0) "Linux refused a live rename"))
      (restore!)
      (set!
        outcome.adopted
        (adopted-decoy? parent (& path) slot kind signature))
      (check-contained parent)
      (when (and (= signature 0) (not outcome.adopted)) (check-staged (& path)))
      (suite.cleanup-stage (& path))
      outcome)))

(defstruct Totals
  (performed i64)
  (windowed i64))

;; Third-party handles on hosted Windows runners can vary which renames are
;; refused between runs, so Windows compares only the outcome.
(define (stable? [first : (& Case)] [second : (& Case)]) : bool
  (cfg
    windows
    (= first.signature second.signature)
    (and
      (= first.signature second.signature)
      (= first.performed second.performed)
      (= first.refused second.refused)
      (= first.adopted second.adopted))))

;; Sweep one slot and substitute across every callback boundary, twice each.
(define (sweep-slot
  [parent : (& str)]
  [checked : (& checked plan.Plan)]
  [calls : i64]
  [slot : i64]
  [kind : i64]) : Totals
  (let
    [performed : i64 0]
    [windowed : i64 0]
    [handle-live : bool false]
    [adopted : bool false]
    (for [mode (iterator.range 0 2)]
      (for [trigger (iterator.range 1 (+ calls 2))]
        (let
          [repeat : bool (= mode 1)]
          [first : Case (run-case parent checked slot kind trigger repeat)]
          [second : Case (run-case parent checked slot kind trigger repeat)]
          (suite.require
            (stable? (& first) (& second))
            "substitution outcome is not stable")
          (+= performed first.performed)
          (+= windowed first.windowed)
          (unless
            repeat
            (cond
              ;; A substitute planted before the slot's exclusive create
              ;; must fail that create. The caller's stage root exists, so
              ;; the first boundary, before open-root, must fail it too.
              [(or first.first-planted (and (= slot 0) (= trigger 1)))
                (suite.require
                  (> first.signature 0)
                  "substitute before exclusive create accepted")]
              ;; Moving the created object away before the writer holds its
              ;; handle fails the same create; once the handle is live, no
              ;; later swap can fail the writer.
              [(> first.live 0)
                (cond
                  [first.adopted
                    (suite.require
                      (not (or handle-live adopted))
                      "directory adopted after its handle was issued")
                    (set! adopted true)]
                  [(= first.signature 0) (set! handle-live true)]
                  [else
                    (suite.require
                      (not handle-live)
                      "substitution after the handle was issued failed")])]
              [else
                (suite.require
                  (= first.signature 0)
                  "unsubstituted stage failed")])))))
    (Totals performed windowed)))

;; Count the callback calls of a clean run and record its open windows.
;; Linux sees every slot's handle issued and closed again by the last call.
(define (counted-calls [parent : (& str)] [checked : (& checked plan.Plan)]) : i64
  (set! swap-open (__tl_make-array i64 open-capacity))
  (for [i (iterator.range 0 open-capacity)]
    (set! (array-ref swap-open i) 0))
  (set! observed-mask 0)
  (set! observed-next 0)
  (let
    [counted : Case (run-case parent checked 1 2 0 false)]
    (suite.require (= counted.signature 0) "unsubstituted stage")
    (cfg
      windows
      unit
      (suite.require
        (and (= observed-next slot-count) (= (open-at swap-calls) 0))
        "clean run issued and closed every slot handle"))
    swap-calls))

;; Linux renames every open slot; Windows may refuse to move a directory
;; while a descendant is open, but renames its files opened with delete
;; sharing.
(define (windowed-required? [slot : i64]) : bool
  (or (>= slot 3) (cfg windows false true)))

(define (sweep [parent : (& str)] [checked : (& checked plan.Plan)]) : unit
  (let
    [calls : i64 (counted-calls parent checked)]
    (suite.require (> calls 10) "writer consults its callback per boundary")
    (for [slot (iterator.range 0 slot-count)]
      (let
        [windowed : i64 0]
        (for [kind (iterator.range 0 4)]
          (when
            (substitute-applies? slot kind)
            (let
              [totals : Totals (sweep-slot parent checked calls slot kind)]
              (suite.require
                (> totals.performed 0)
                "slot substitution was never performed")
              (+= windowed totals.windowed))))
        (when
          (windowed-required? slot)
          (suite.require
            (> windowed 0)
            "slot was never substituted while its handle was open"))))))

;; A worker toggles `a` against the outside link while the writer runs.
(define race-rounds : i64
  48)
(define race-toggles : i64
  400)

(define (toggle-worker) : i64
  (for [_ (iterator.range 0 race-toggles)]
    (unsafe
      (swap!)))
  0)

(define (concurrent-race [parent : (& str)] [checked : (& checked plan.Plan)]) : unit
  (for [_ (iterator.range 0 race-rounds)]
    (let
      [path : String (suite.temp parent "concurrent-race")]
      (arm!
        (string.copy (& path))
        1
        (suite.child (& path) "a")
        (suite.child parent "held")
        (suite.child parent "link-dir")
        0
        false)
      (match (worker.spawn
        (lambda () : i64
          (toggle-worker)))
        [(I64SpawnErr reason) (io.panic reason)]
        [(I64SpawnOk toggler)
          (let
            [result : (stage.Result checked)
              (stage.materialize
                checked
                (& path)
                suite.record-lookup
                rooted.never-cancelled
                (suite.options false))]
            (suite.require
              (= (worker.join-value-or (worker.join toggler) 10) 0)
              "race worker")
            (match result
              [(Ok _) unit]
              [(Err (Filesystem 0 (CreateDirectory) status))
                (suite.require
                  (not (rooted.ok? status.operation))
                  "raced create failure")]
              [_ (io.panic "raced substitution escaped its own create")]))])
      (restore!)
      (check-contained parent)
      (suite.cleanup-stage (& path)))))

(define (make-link [link : (& str)] [target : (& str)]) : unit
  (suite.require
    (process.result-success?
      (process.output
        (cfg
          windows
          (process.command
            "C:\\Windows\\System32\\cmd.exe"
            (process.args-cons
              "/D"
              (process.args-cons
                "/C"
                (process.args-cons
                  "mklink"
                  (process.args-cons
                    "/J"
                    (process.args-cons
                      (string.replace (string.copy link) "/" "\\")
                      (process.args-cons
                        (string.replace (string.copy target) "/" "\\")
                        (process.args-empty))))))))
          (process.command
            "/bin/ln"
            (process.args-cons
              "-s"
              (process.args-cons
                (string.copy target)
                (process.args-cons (string.copy link) (process.args-empty))))))))
    "create substitute link"))

(define (remove-link [link : (& str)]) : unit
  (cfg
    windows
    (suite.require (= (fs.remove-dir-status link) 0) "remove junction")
    (suite.require-io (fs.try-remove-file link))))

;; Run the replacement sweep with an outside sentinel. `concurrent` adds the
;; threaded race; fault-hook builds share global counters and omit it.
(define (run [concurrent : bool]) : i64
  (let
    [cwd : String (fs.current-dir)]
    [parent : String (suite.temp (& cwd) "git-stage-race")]
    [outside : String (suite.child (& parent) "outside")]
    [decoy : String (suite.child (& parent) "decoy-dir")]
    [link-dir : String (suite.child (& parent) "link-dir")]
    [link-file : String (suite.child (& parent) "link-file")]
    (suite.require (= (fs.mkdir-status (& outside)) 0) "outside directory")
    (suite.require (= (fs.mkdir-status (& decoy)) 0) "decoy directory")
    (suite.put (& (suite.child (& outside) "sentinel")) "outside")
    (suite.put (& (suite.child (& parent) "decoy-file")) "decoy")
    (make-link (& link-dir) (& outside))
    (when
      (substitute-supported? 1)
      (make-link (& link-file) (& (suite.child (& outside) "sentinel"))))
    (let
      [checked : plan.Plan (suite.fixture-plan suite.record-lookup false)]
      (sweep (& parent) (& checked))
      (when concurrent (concurrent-race (& parent) (& checked))))
    (remove-link (& link-dir))
    (when (substitute-supported? 1) (remove-link (& link-file)))
    (suite.require-io
      (fs.try-remove-file (& (suite.child (& parent) "decoy-file"))))
    (suite.require-io (fs.try-remove-dir (& decoy)))
    (suite.require-io
      (fs.try-remove-file (& (suite.child (& outside) "sentinel"))))
    (suite.require-io (fs.try-remove-dir (& outside)))
    (suite.require-io (fs.try-remove-dir (& parent)))
    42))