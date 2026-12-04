(import git_checkout_materialize_core as stage)
(import git_checkout_plan_core as plan)
(import git_object_core as git)
(import stdlib.byte_buf as bytes)
(import stdlib.fs)
(import stdlib.fs_rooted as rooted)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as worker)
(cfg
  (all linux fs-rooted-linux-test-hooks)
  (import stdlib.fs_rooted_linux as linux))
(cfg
  (all windows rooted-windows-test)
  (import stdlib.fs_rooted_windows as windows))

(define (require [ok : bool] [message : String]) : unit
  (unless ok (io.panic message)))

(define (format-for [wide : bool]) : git.GitObjectFormat
  (if wide
    (git.Sha256)
    (git.Sha1)))

(define (oid [format : git.GitObjectFormat] [hex : (& str)]) : git.GitObjectId
  (match (git.git-object-id-from-hex format hex)
    [(Ok id) id]
    [(Err message) (io.panic message)]))

(define (decode-hex [hex : (& str)]) : bytes.ByteBuf
  (let
    [size : i64 (/ (string.string-length hex) 2)]
    [data : bytes.ByteBuf (bytes.from-array (__tl_make-array u8 size))]
    (for [i (iterator.range 0 size)]
      (let
        [high
          (git.git-object-hex-digit (cast (string.char-at hex (* i 2)) : i64))]
        [low
          (git.git-object-hex-digit
            (cast (string.char-at hex (+ (* i 2) 1)) : i64))]
        (bytes.bytes-set!
          (bytes.as-mut-bytes (&mut data))
          i
          (cast (+ (* high 16) low) : u8))))
    data))

;; Git cat-file supplied the raw commit, tree and blob bytes from the same
;; checkout in SHA-1 and SHA-256 repositories. Check the ceiling before
;; decoding a body. Commit resolution, planning and staging verify the IDs.
(define (fixture-object
  [hex : (& str)]
  [ceiling : i64]
  [kind : git.GitObjectKind]
  [body : (& str)]) : plan.SourceResult
  (let
    [size (/ (string.string-length body) 2)]
    (if (> size ceiling)
      (OverLimit)
      (let
        [data (decode-hex body)]
        (Object
          (git.GitObjectRecord
            (oid (format-for (= (string.string-length hex) 64)) hex)
            kind
            (bytes.bytes-to-string (bytes.as-bytes (& data))))
          size)))))

(define (record-lookup [hex : String] [ceiling : i64]) : plan.SourceResult
  (cond
    [(string.eq (& hex) "226f56c5d03bee6764acac8500214ea53bcf8a9e")
      (fixture-object
        (& hex)
        ceiling
        (git.Commit)
        "7472656520636235363434326339353265373938653739636361316238663634623432333864643563626138380a617574686f72204578616d706c65203c6140623e2030202b303030300a636f6d6d6974746572204578616d706c65203c6140623e2030202b303030300a0a666978747572650a")]
    [(string.eq (& hex) "4b825dc642cb6eb9a060e54bf8d69288fbee4904")
      (fixture-object (& hex) ceiling (git.Tree) "")]
    [(string.eq (& hex) "615b732df85f68c41b41266bc4b46b58316a11e4")
      (fixture-object
        (& hex)
        ceiling
        (git.Tree)
        "34303030302065004b825dc642cb6eb9a060e54bf8d69288fbee49043130303735352072756e00f5bdd214e01603ecd6c83be9f66d88579c588ec6")]
    [(string.eq (& hex) "8e5da76b24d9a89e507982011ad21f4c191580f6")
      (fixture-object (& hex) ceiling (git.Blob) "68656c6c6f00776f726c640a")]
    [(string.eq (& hex) "cb56442c952e798e79cca1b8f64b4238dd5cba88")
      (fixture-object
        (& hex)
        ceiling
        (git.Tree)
        "3430303030206100615b732df85f68c41b41266bc4b46b58316a11e4313030363434207a008e5da76b24d9a89e507982011ad21f4c191580f6")]
    [(string.eq (& hex) "f5bdd214e01603ecd6c83be9f66d88579c588ec6")
      (fixture-object (& hex) ceiling (git.Blob) "72756e0a")]
    [(string.eq
        (& hex)
        "0d1d05d3b31905f2b2fd47beb08e9637b0f41645be45a08848660b78d5b49881")
      (fixture-object
        (& hex)
        ceiling
        (git.Commit)
        "7472656520313831316438656465626164303563336331393733633338316262646338613432616338323164303261343064636132633530326132336639366637336134650a617574686f72204578616d706c65203c6140623e2030202b303030300a636f6d6d6974746572204578616d706c65203c6140623e2030202b303030300a0a666978747572650a")]
    [(string.eq
        (& hex)
        "1811d8edebad05c3c1973c381bbdc8a42ac821d02a40dca2c502a23f96f73a4e")
      (fixture-object
        (& hex)
        ceiling
        (git.Tree)
        "3430303030206100296a12ef5743d30d4c779348606f0a9b42a813f7f0921a7fb5ec4cd374ee35cd313030363434207a003d53e8ae3bbd918c865e7623dd1b6ca06d84929a016318c1b3a94308564947e3")]
    [(string.eq
        (& hex)
        "296a12ef5743d30d4c779348606f0a9b42a813f7f0921a7fb5ec4cd374ee35cd")
      (fixture-object
        (& hex)
        ceiling
        (git.Tree)
        "34303030302065006ef19b41225c5369f1c104d45d8d85efa9b057b53b14b4b9b939dd74decc53213130303735352072756e00858b48861f11fffc7d2a08838d60dee64e644ad2f1bf48cb616a67e1fd89a762")]
    [(string.eq
        (& hex)
        "3d53e8ae3bbd918c865e7623dd1b6ca06d84929a016318c1b3a94308564947e3")
      (fixture-object (& hex) ceiling (git.Blob) "68656c6c6f00776f726c640a")]
    [(string.eq
        (& hex)
        "6ef19b41225c5369f1c104d45d8d85efa9b057b53b14b4b9b939dd74decc5321")
      (fixture-object (& hex) ceiling (git.Tree) "")]
    [(string.eq
        (& hex)
        "858b48861f11fffc7d2a08838d60dee64e644ad2f1bf48cb616a67e1fd89a762")
      (fixture-object (& hex) ceiling (git.Blob) "72756e0a")]
    [else (Missing)]))

(define (resolve-lookup
  [lookup : (-> String i64 plan.SourceResult)]
  [hex : String]) : git.ResultGitObjectRecord
  (match (lookup hex 4096)
    [(Object record _) (Ok record)]
    [_ (Missing)]))

(define (fixture-plan
  [lookup : (-> String i64 plan.SourceResult)]
  [wide : bool]) : plan.Plan
  (let
    [format (format-for wide)]
    [hex : String
      (if wide
        "0d1d05d3b31905f2b2fd47beb08e9637b0f41645be45a08848660b78d5b49881"
        "226f56c5d03bee6764acac8500214ea53bcf8a9e")]
    [refs : (__tl_dyn-array git.GitAdvertisedRef)
      (__tl_make-array git.GitAdvertisedRef 1)]
    [digest (stage.native-digest format)]
    (set!
      (array-ref refs 0)
      (git.GitAdvertisedRef "HEAD" (oid format (& hex)) false "" (git.Absent)))
    (match (git.git-object-resolve-verified-commit
      format
      (git.ExactId hex)
      (& refs)
      (& (git.GitObjectLimits 4096 10 0 0 1 0 1))
      (lambda ([hex : String]) : git.ResultGitObjectRecord
        (resolve-lookup lookup hex))
      digest)
      [(Err reason) (io.panic reason)]
      [(Ok commit)
        (match (plan.build-plan
          (& commit)
          (plan.v1-limits)
          (& (plan.Source lookup digest)))
          [(Err _) (io.panic "fixture preflight")]
          [(Ok checked) checked])])))

(define (temp [parent : (& str)] [prefix : (& str)]) : String
  (match (fs.try-create-temp-dir-in parent prefix)
    [(OkIoString path) path]
    [_ (io.panic "create temporary directory")]))

(define (require-io [status : io.ResultIoUnit]) : unit
  (match status
    [(OkIoUnit) unit]
    [_ (io.panic "fixture filesystem operation")]))

(define (child [path : (& str)] [suffix : (& str)]) : String
  (string.concat3-borrowed path "/" suffix))

(define (put [path : (& str)] [text : (& str)]) : unit
  (require-io (io.try-write-file path (bytes.str-as-bytes text))))

(define (check-file [path : (& str)] [data : (& str)] [executable : bool]) : unit
  (require
    (fs.regular-file-matches? path (string.string-length data) executable)
    "file size or mode")
  (match (io.try-read-file path)
    [(OkIoBytes content)
      (let
        [actual (bytes.bytes-to-string (bytes.as-bytes (& content)))]
        (require (string.eq (& actual) data) "file bytes"))]
    [_ (io.panic "read file")]))

(define (check-absent [path : (& str)]) : unit
  (match (io.try-read-file path)
    [(OkIoBytes _) (io.panic "unexpected staged file")]
    [_ unit]))

(define (cleanup-stage [path : (& str)]) : unit
  (require-io (fs.try-remove-file-if-exists (& (child path "a/run"))))
  (require-io (fs.try-remove-file-if-exists (& (child path "z"))))
  (require-io (fs.try-remove-dir-if-exists (& (child path "a/e"))))
  (require-io (fs.try-remove-dir-if-exists (& (child path "a"))))
  (require-io (fs.try-remove-dir path)))

(define (options [flush : bool]) : stage.Options
  (stage.Options flush))

(define (require-success
  [result : (stage.Result checked)]
  [checked : (& checked plan.Plan)]) : unit
  (match result
    [(Ok inventory)
      (require
        (string.eq inventory (plan.inventory-bytes checked))
        "exact inventory")]
    [(Err _) (io.panic "materialization failed")]))

(define (success-test
  [lookup : (-> String i64 plan.SourceResult)]
  [parent : (& str)]
  [wide : bool]) : unit
  (let
    [checked : plan.Plan (fixture-plan lookup wide)]
    [path : String (temp parent "valid")]
    [repeat : String (temp parent "repeat")]
    (require-success
      (stage.materialize
        (& checked)
        (& path)
        lookup
        rooted.never-cancelled
        (options true))
      (& checked))
    (require-success
      (stage.materialize
        (& checked)
        (& repeat)
        lookup
        rooted.never-cancelled
        (options false))
      (& checked))
    (match (fs.try-file-kind-no-follow (& (child (& path) "a/e")))
      [(OkFsFileKind kind)
        (require (fs.file-kind-directory? kind) "nested empty tree")]
      [_ (io.panic "missing nested empty tree")])
    (check-file (& (child (& path) "a/run")) "run\n" true)
    (let
      [binary (decode-hex "68656c6c6f00776f726c640a")]
      [expected (bytes.bytes-to-string (bytes.as-bytes (& binary)))]
      (check-file (& (child (& path) "z")) (& expected) false))
    (match (stage.materialize
      (& checked)
      (& path)
      lookup
      rooted.never-cancelled
      (options false))
      [(Err (Filesystem 0 (CreateDirectory) status))
        (require
          (match status.operation
            [(AlreadyExists) true]
            [_ false])
          "existing directory")]
      [_ (io.panic "reused stage succeeded")])
    (cleanup-stage (& repeat))
    (cleanup-stage (& path))))

(define (existing-file-test
  [lookup : (-> String i64 plan.SourceResult)]
  [parent : (& str)]
  [checked : (& plan.Plan)]) : unit
  (let
    [path (temp parent "existing")]
    [existing (child (& path) "z")]
    (put (& existing) "caller bytes")
    (match (stage.materialize
      checked
      (& path)
      lookup
      rooted.never-cancelled
      (options false))
      [(Err (Filesystem 3 (CreateFile) status))
        (require
          (match status.operation
            [(AlreadyExists) true]
            [_ false])
          "existing file")]
      [_ (io.panic "existing file was replaced")])
    (check-file (& existing) "caller bytes" false)
    (cleanup-stage (& path))))

(define cancel-requested : bool
  false)

(define (cancelled) : bool
  cancel-requested)

(define (cancel-lookup
  [lookup : (-> String i64 plan.SourceResult)]
  [hex : String]
  [size : i64]) : plan.SourceResult
  (set! cancel-requested true)
  (lookup hex size))

(define (cancellation-test
  [lookup : (-> String i64 plan.SourceResult)]
  [parent : (& str)]
  [checked : (& plan.Plan)]) : unit
  (let
    [path (temp parent "cancel")]
    (set! cancel-requested true)
    (match (stage.materialize
      checked
      (& path)
      lookup
      cancelled
      (stage.Options true))
      [(Err (Cancelled -1)) unit]
      [_ (io.panic "initial cancellation")])
    (set! cancel-requested false)
    (match (stage.materialize
      checked
      (& path)
      (lambda ([hex : String] [size : i64]) : plan.SourceResult
        (cancel-lookup lookup hex size))
      cancelled
      (stage.Options true))
      [(Err (Cancelled 2)) unit]
      [_ (io.panic "cancellation after lookup")])
    (check-absent (& (child (& path) "a/run")))
    (check-absent (& (child (& path) "z")))
    (cleanup-stage (& path))))

(define (broken-lookup
  [lookup : (-> String i64 plan.SourceResult)]
  [fault : i64]) : (-> String i64 plan.SourceResult)
  (lambda ([hex : String] [size : i64]) : plan.SourceResult
    (match (lookup hex size)
      [(Object record length)
        (cond
          [(= fault 0) (Missing)]
          [(= fault 1) (OverLimit)]
          [(= fault 2)
            (Object
              (git.GitObjectRecord record.id (git.Tree) record.content)
              length)]
          [(= fault 3)
            (Object (git.GitObjectRecord record.id (git.Blob) "abc") 3)]
          [(= fault 4)
            (Object (git.GitObjectRecord record.id (git.Blob) "extra") 5)]
          [(= fault 5) (Object record (+ length 1))]
          [(= fault 6)
            (Object (git.GitObjectRecord record.id (git.Blob) "bad\n") length)]
          [else
            (Object
              (git.GitObjectRecord
                (oid (git.Sha1) "226f56c5d03bee6764acac8500214ea53bcf8a9e")
                (git.Blob)
                record.content)
              length)])]
      [_ (io.panic "expected fixture blob")])))

(define (lookup-tests
  [lookup : (-> String i64 plan.SourceResult)]
  [parent : (& str)]
  [checked : (& plan.Plan)]) : unit
  (for [fault (iterator.range 0 8)]
    (let
      [path (temp parent "lookup")]
      (match (stage.materialize
        checked
        (& path)
        (broken-lookup lookup fault)
        rooted.never-cancelled
        (options false))
        [(Err (Blob 2 class))
          (require
            (match class
              [(MissingObject) (= fault 0)]
              [(ObjectKind) (= fault 2)]
              [(ObjectLength) (or (= fault 1) (and (>= fault 3) (<= fault 5)))]
              [(ObjectIdentity) (>= fault 6)]
              [_ false])
            "lookup failure class")]
        [_ (io.panic "unverified blob accepted")])
      (check-absent (& (child (& path) "a/run")))
      (check-absent (& (child (& path) "z")))
      (cleanup-stage (& path)))))

;; The two workers share these values until join. Only the test driver writes
;; them, before spawn. The worker closure has no transferred captures.
(cfg
  (not (any fs-rooted-linux-test-hooks rooted-windows-test))
  (define concurrent-lookup : (-> String i64 plan.SourceResult)
    record-lookup))
(cfg
  (not (any fs-rooted-linux-test-hooks rooted-windows-test))
  (define concurrent-path : String
    ""))

(cfg
  (not (any fs-rooted-linux-test-hooks rooted-windows-test))
  (define (concurrent-attempt [lookup : (-> String i64 plan.SourceResult)]) : i64
    (let
      [checked : plan.Plan (fixture-plan lookup false)]
      (match (stage.materialize
        (& checked)
        (& concurrent-path)
        lookup
        rooted.never-cancelled
        (options false))
        [(Ok _) 1]
        [(Err (Filesystem 0 (CreateDirectory) status))
          (match status.operation
            [(AlreadyExists) 0]
            [_ 10])]
        [_ 10]))))

(cfg
  (not (any fs-rooted-linux-test-hooks rooted-windows-test))
  (define (concurrent-test
    [lookup : (-> String i64 plan.SourceResult)]
    [parent : (& str)]) : unit
    (set! concurrent-path (temp parent "concurrent"))
    (set! concurrent-lookup lookup)
    (match (worker.spawn
      (lambda () : i64
        (concurrent-attempt concurrent-lookup)))
      [(I64SpawnErr reason) (io.panic reason)]
      [(I64SpawnOk first)
        (let
          [second : i64 (concurrent-attempt lookup)]
          [joined : i64 (worker.join-value-or (worker.join first) 10)]
          (require (= (+ joined second) 1) "one exclusive winner"))])
    (check-file (& (child (& concurrent-path) "a/run")) "run\n" true)
    (cleanup-stage (& concurrent-path))))

(cfg
  (all linux fs-rooted-linux-test-hooks)
  (define (linux-fault
    [lookup : (-> String i64 plan.SourceResult)]
    [parent : (& str)]
    [checked : (& plan.Plan)]
    [syscall-kind : i64]
    [call : i64]
    [closes : i64]) : unit
    (let
      [path (temp parent "io-fault")]
      (linux.linux-rooted-test-reset!)
      (linux.linux-rooted-test-fail-on! syscall-kind call 5)
      (match (stage.materialize
        checked
        (& path)
        lookup
        rooted.never-cancelled
        (options true))
        [(Err (Filesystem index phase status))
          (require
            (match phase
              [(OpenRoot) (= index -1)]
              [(CreateDirectory) (= index 0)]
              [(CreateFile) (= index 2)]
              [(FinishFile) (= index 2)]
              [(CloseDirectory) (or (= index -1) (= index 0) (= index 1))])
            "fault identifies the attempted entry")
          (require
            (or
              (not (rooted.ok? status.operation))
              (not (rooted.ok? status.close)))
            "native fault details")]
        [_ (io.panic "I/O fault accepted")])
      (require
        (=
          (linux.linux-rooted-test-call-count
            linux.fs-linux-rooted-syscall-kind-close)
          closes)
        "all issued handles closed once")
      (linux.linux-rooted-test-reset!)
      (cleanup-stage (& path)))))

(cfg
  (all linux fs-rooted-linux-test-hooks)
  (define (linux-fault-tests
    [lookup : (-> String i64 plan.SourceResult)]
    [parent : (& str)]
    [checked : (& plan.Plan)]) : unit
    (linux-fault
      lookup
      parent
      checked
      linux.fs-linux-rooted-syscall-kind-openat
      1
      0)
    (linux-fault
      lookup
      parent
      checked
      linux.fs-linux-rooted-syscall-kind-mkdirat
      1
      1)
    (linux-fault
      lookup
      parent
      checked
      linux.fs-linux-rooted-syscall-kind-openat2
      3
      3)
    (linux-fault
      lookup
      parent
      checked
      linux.fs-linux-rooted-syscall-kind-write
      1
      4)
    (linux-fault
      lookup
      parent
      checked
      linux.fs-linux-rooted-syscall-kind-fchmod
      3
      4)
    (linux-fault
      lookup
      parent
      checked
      linux.fs-linux-rooted-syscall-kind-fsync
      1
      4)
    ;; In preorder completion, e closes first, run second and root fifth.
    (linux-fault
      lookup
      parent
      checked
      linux.fs-linux-rooted-syscall-kind-close
      1
      3)
    (linux-fault
      lookup
      parent
      checked
      linux.fs-linux-rooted-syscall-kind-close
      2
      4)
    (linux-fault
      lookup
      parent
      checked
      linux.fs-linux-rooted-syscall-kind-close
      5
      5)))

(cfg
  (all linux fs-rooted-linux-test-hooks)
  (define (cancel-after-write) : bool
    (>
      (linux.linux-rooted-test-call-count
        linux.fs-linux-rooted-syscall-kind-write)
      0)))

(cfg
  (all linux fs-rooted-linux-test-hooks)
  (define (linux-cancel-write-test
    [lookup : (-> String i64 plan.SourceResult)]
    [parent : (& str)]
    [checked : (& plan.Plan)]) : unit
    (let
      [path (temp parent "cancel-write")]
      (linux.linux-rooted-test-reset!)
      (linux.linux-rooted-test-set-write-max! 2)
      (match (stage.materialize
        checked
        (& path)
        lookup
        cancel-after-write
        (stage.Options true))
        [(Err (Filesystem 2 (FinishFile) status))
          (require
            (and
              (match status.operation
                [(Cancelled) true]
                [_ false])
              (rooted.ok? status.close))
            "cancelled write was closed")]
        [_ (io.panic "write cancellation accepted")])
      (require
        (=
          (linux.linux-rooted-test-call-count
            linux.fs-linux-rooted-syscall-kind-close)
          4)
        "cancelled write closed all issued handles")
      (linux.linux-rooted-test-reset!)
      (check-absent (& (child (& path) "z")))
      (cleanup-stage (& path)))))

(cfg
  (all windows rooted-windows-test)
  (define (windows-lookup-fault
    [lookup : (-> String i64 plan.SourceResult)]
    [fault : windows.TestFault]) : (-> String i64 plan.SourceResult)
    (lambda ([hex : String] [size : i64]) : plan.SourceResult
      (windows.inject! fault)
      (lookup hex size))))

(cfg
  (all windows rooted-windows-test)
  (define (windows-fault-tests
    [lookup : (-> String i64 plan.SourceResult)]
    [parent : (& str)]
    [checked : (& checked plan.Plan)]) : unit
    (let
      [path (temp parent "root-fault")]
      [before : i64 windows.test-close-count]
      (windows.inject! windows.Query)
      (match (stage.materialize
        checked
        (& path)
        lookup
        rooted.never-cancelled
        (options true))
        [(Err (Filesystem -1 (OpenRoot) status))
          (require
            (and
              (match status.operation
                [(IoFailure) true]
                [_ false])
              (rooted.ok? status.close))
            "failed root query was closed")]
        [_ (io.panic "root query fault accepted")])
      (windows.inject! windows.Normal)
      (require (= (- windows.test-close-count before) 1) "root closed once")
      (cleanup-stage (& path)))
    (let
      [path (temp parent "directory-close-fault")]
      [before : i64 windows.test-close-count]
      (windows.inject! windows.FlushAndClose)
      (match (stage.materialize
        checked
        (& path)
        lookup
        rooted.never-cancelled
        (options true))
        [(Err (Filesystem 1 (CloseDirectory) status))
          (require
            (match status.close
              [(CloseFailure) true]
              [_ false])
            "subtree close failed")]
        [_ (io.panic "directory close fault accepted")])
      (windows.inject! windows.Normal)
      (require
        (= (- windows.test-close-count before) 3)
        "three directories closed once")
      (cleanup-stage (& path)))
    (let
      [faults (array (windows.ZeroWrite) (windows.FlushAndClose))]
      (for [i (iterator.range 0 2)]
        (let
          [path (temp parent "io-fault")]
          [before : i64 windows.test-close-count]
          [result : (stage.Result checked)
            (stage.materialize
              checked
              (& path)
              (windows-lookup-fault lookup (array-ref faults i))
              rooted.never-cancelled
              (options true))]
          (windows.inject! windows.Normal)
          (match result
            [(Err (Filesystem 2 (FinishFile) status))
              (require
                (match status.operation
                  [(WriteFailure) (and (= i 0) (rooted.ok? status.close))]
                  [(FlushFailure)
                    (and
                      (= i 1)
                      (match status.close
                        [(CloseFailure) true]
                        [_ false]))]
                  [_ false])
                "native fault details")]
            [_ (io.panic "I/O fault accepted")])
          (require
            (= (- windows.test-close-count before) 4)
            "all issued handles closed once")
          (cleanup-stage (& path)))))))

(define (run [lookup : (-> String i64 plan.SourceResult)]) : i64
  (let
    [parent : String (temp "." "git-stage")]
    [sentinel : String (child (& parent) "sentinel")]
    (put (& sentinel) "outside")
    (success-test lookup (& parent) false)
    (success-test lookup (& parent) true)
    (let
      [checked : plan.Plan (fixture-plan lookup false)]
      (existing-file-test lookup (& parent) (& checked))
      (lookup-tests lookup (& parent) (& checked))
      (cancellation-test lookup (& parent) (& checked)))
    (cfg
      (not (any fs-rooted-linux-test-hooks rooted-windows-test))
      (concurrent-test lookup (& parent)))
    (check-file (& sentinel) "outside" false)
    (require-io (fs.try-remove-file (& sentinel)))
    (require-io (fs.try-remove-dir (& parent)))
    42))

(cfg
  (any (all linux fs-rooted-linux-test-hooks) (all windows rooted-windows-test))
  (define (run-faults [lookup : (-> String i64 plan.SourceResult)]) : i64
    (let
      [parent : String (temp "." "git-stage-faults")]
      [sentinel : String (child (& parent) "sentinel")]
      (put (& sentinel) "outside")
      (let
        [checked : plan.Plan (fixture-plan lookup false)]
        (cfg
          (all linux fs-rooted-linux-test-hooks)
          (begin
            (linux-fault-tests lookup (& parent) (& checked))
            (linux-cancel-write-test lookup (& parent) (& checked))))
        (cfg
          (all windows rooted-windows-test)
          (windows-fault-tests lookup (& parent) (& checked))))
      (check-file (& sentinel) "outside" false)
      (require-io (fs.try-remove-file (& sentinel)))
      (require-io (fs.try-remove-dir (& parent)))
      42)))