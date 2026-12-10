;; Native API contract. The shell supplies an isolated working directory,
;; a fixed junction, an ordinary directory and two independent callers.
(import stdlib.fs_rooted_windows as rooted)
(import stdlib.byte_buf)
(import stdlib.fs)
(import stdlib.string)
(import stdlib.iterator)

(define (never) : bool
  false)

(define (ok? [r : rooted.Outcome]) : bool
  (match r
    [(Ok) true]
    [_ false]))

(define (closed? [r : rooted.Outcome]) : bool
  (match r
    [(Closed) true]
    [_ false]))

(define (rejected? [dir : (& rooted.Directory)] [name : (& str)]) : bool
  (with
    ([f (rooted.create-file dir name 255 never) rooted.drop-file])
    (match (rooted.file-status (& f)).operation
      [(InvalidComponent) true]
      [_ false])))

(define polls : i64
  0)

(define (cancel-on-second-poll) : bool
  (+= polls 1)
  (= polls 2))

(define (cancel-test [dir : (& rooted.Directory)]) : bool
  (let
    [count : i64 rooted.test-close-count]
    (with
      ([f
          (rooted.create-file dir "cancel" 255 cancel-on-second-poll)
          rooted.drop-file])
      (let
        [s : rooted.Status (rooted.file-status (& f))]
        (unless
          (and
            (match s.operation
              [(Cancelled) true]
              [_ false])
            (ok? s.close))
          (return false))))
    (= rooted.test-close-count (+ count 1))))

(define (finish [f : (&mut rooted.File)] [n : i64]) : rooted.Finished
  (let
    [contents : String "payload"]
    (rooted.finish! f (byte_buf.str-as-bytes (& contents)) n true true never)))

(define (io-tests [dir : (& rooted.Directory)]) : bool
  (let
    [count : i64 rooted.test-close-count]
    (with
      ([f (rooted.create-file dir "length" 255 never) rooted.drop-file])
      (let
        [result : rooted.Finished (finish (&mut f) 8)]
        (unless
          (and
            (match result.status.operation
              [(LengthMismatch) true]
              [_ false])
            (ok? result.status.close))
          (return false))))
    (with
      ([f (rooted.create-file dir "write" 255 never) rooted.drop-file])
      (rooted.inject! rooted.ZeroWrite)
      (let
        [result : rooted.Finished (finish (&mut f) 7)]
        (unless
          (match result.status.operation
            [(WriteFailure) true]
            [_ false])
          (return false)))
      (rooted.inject! rooted.Normal))
    (with
      ([f (rooted.create-file dir "flush" 255 never) rooted.drop-file])
      (rooted.inject! rooted.FlushAndClose)
      (let
        [data : String "payload"]
        [first : rooted.Outcome
          (rooted.write-file!
            (&mut f)
            (byte_buf.str-as-bytes (& data))
            7
            true
            never)]
        [result : rooted.Finished (finish (&mut f) 8)]
        (unless
          (and
            (match first
              [(FlushFailure) true]
              [_ false])
            (match result.status.operation
              [(FlushFailure) true]
              [_ false])
            (match result.status.close
              [(CloseFailure) true]
              [_ false]))
          (return false)))
      (rooted.inject! rooted.Normal)
      (unless (closed? (finish (&mut f) 7).status.operation) (return false)))
    (= rooted.test-close-count (+ count 3))))

(define (early-return [dir : (& rooted.Directory)]) : bool
  (with
    ([file (rooted.create-file dir "early" 255 never) rooted.drop-file])
    (return (ok? (rooted.file-status (& file)).operation))))

(define (no-flush [dir : (& rooted.Directory)]) : bool
  (with
    ([file (rooted.create-file dir "empty" 255 never) rooted.drop-file])
    (rooted.inject! rooted.FlushAndClose)
    (let
      [data : String ""]
      [r : rooted.Finished
        (rooted.finish!
          (&mut file)
          (byte_buf.str-as-bytes (& data))
          0
          false
          false
          never)]
      (rooted.inject! rooted.Normal)
      (and
        (ok? r.status.operation)
        (not r.executable)
        (match r.status.close
          [(CloseFailure) true]
          [_ false])))))

(define (root-tests) : bool
  (with
    ([dir (rooted.open-root "junction" never) rooted.drop-directory])
    (let
      [s : rooted.Status (rooted.directory-status (& dir))]
      (unless
        (and
          (match s.operation
            [(UnsafeResolution) true]
            [_ false])
          (ok? s.close))
        (return false))))
  (with
    ([dir (rooted.open-root "plain" never) rooted.drop-directory])
    (let
      [s : rooted.Status (rooted.directory-status (& dir))]
      (unless
        (and
          (match s.operation
            [(WrongKind) true]
            [_ false])
          (ok? s.close))
        (return false))))
  (rooted.inject! rooted.Query)
  (with
    ([dir (rooted.open-root "." never) rooted.drop-directory])
    (let
      [s : rooted.Status (rooted.directory-status (& dir))]
      (unless
        (and
          (match s.operation
            [(IoFailure) true]
            [_ false])
          (ok? s.close))
        (return false))))
  (rooted.inject! rooted.Normal)
  true)

(define (marked? [s : rooted.Status]) : bool
  (and
    (ok? s.close)
    (match s.operation
      [(DispositionMarked) true]
      [_ false])))

(define (read-payload?
  [reader : (&mut rooted.Reader)]
  [buf : (&mut byte_buf.ByteBuf)]
  [expected : (& str)]) : bool
  (and
    (match (rooted.read-into! reader (byte_buf.as-mut-bytes buf) 16 never)
      [(Progress n) (= n (string.string-length expected))]
      [_ false])
    (all? [i (iterator.range 0 (string.string-length expected))]
      (=
        (byte_buf.get buf i (cast 0 : u8))
        (cast (string.string-ref expected i) : u8)))
    (match (rooted.read-into! reader (byte_buf.as-mut-bytes buf) 16 never)
      [(EndOfFile) true]
      [_ false])))

(define (cancelled? [result : rooted.Outcome]) : bool
  (match result
    [(Cancelled) true]
    [_ false]))

(define (cancelled-stage [dir : (& rooted.Directory)]) : bool
  (with
    ([stage (rooted.create-file dir "stage" 255 never) rooted.drop-file])
    (let
      [data : String "payload"]
      [buf : byte_buf.ByteBuf (byte_buf.from-string "................")]
      (set! polls 0)
      (unless
        (cancelled?
          (rooted.write-file!
            (&mut stage)
            (byte_buf.str-as-bytes (& data))
            7
            false
            cancel-on-second-poll))
        (return false))
      (unless
        (cancelled?
          (rooted.write-file!
            (&mut stage)
            (byte_buf.str-as-bytes (& data))
            7
            false
            never))
        (return false))
      (let
        [r
          (rooted.rename-file!
            (&mut stage)
            dir
            "unavailable"
            255
            rooted.NoReplace
            rooted.FileData
            never)]
        (unless
          (and
            (cancelled? r.operation)
            (match r.flush
              [(NotAttempted) true]
              [_ false]))
          (return false)))
      (with
        ([reader (rooted.open-reader dir "stage" 255 never) rooted.drop-reader])
        (unless
          (read-payload? (&mut reader) (&mut buf) "payload")
          (return false)))
      (marked? (rooted.remove-file! (&mut stage) never)))))

(define (publication [dir : (& rooted.Directory)]) : i64
  (with
    ([stage (rooted.create-file dir "stage" 255 never) rooted.drop-file]
      [old (rooted.open-reader dir "PLAIN" 255 never) rooted.drop-reader])
    (let
      [data : String "replacement"]
      [buf : byte_buf.ByteBuf (byte_buf.from-string "................")]
      (unless
        (ok?
          (rooted.write-file!
            (&mut stage)
            (byte_buf.str-as-bytes (& data))
            11
            false
            never))
        (return 20))
      (rooted.inject! rooted.FlushAndClose)
      (let
        [r : rooted.Publication
          (rooted.rename-file!
            (&mut stage)
            dir
            "unavailable"
            255
            rooted.NoReplace
            rooted.FileData
            never)]
        (unless
          (and
            (match r.operation
              [(NotAttempted) true]
              [_ false])
            (match r.flush
              [(FlushFailure) true]
              [_ false]))
          (return 35)))
      (rooted.inject! rooted.RenameFailure)
      (let
        [r : rooted.Publication
          (rooted.rename-file!
            (&mut stage)
            dir
            "unavailable"
            255
            rooted.NoReplace
            rooted.FileData
            never)]
        (unless
          (and
            (match r.operation
              [(IoFailure) true]
              [_ false])
            (ok? r.flush))
          (return 36)))
      (rooted.inject! rooted.Normal)
      (unless
        (match (rooted.rename-file!
          (&mut stage)
          dir
          "unavailable"
          255
          rooted.NoReplace
          rooted.Namespace
          never).operation
          [(Unsupported) true]
          [_ false])
        (return 21))
      (unless
        (match (rooted.rename-file!
          (&mut stage)
          dir
          "plain"
          255
          rooted.NoReplace
          rooted.Visible
          never).operation
          [(AlreadyExists) true]
          [_ false])
        (return 22))
      (unless
        (match (rooted.rename-file!
          (&mut stage)
          dir
          "busy"
          255
          rooted.ReplaceExisting
          rooted.Visible
          never).operation
          [(SharingViolation) true]
          [_ false])
        (return 23))
      (unless
        (ok?
          (rooted.rename-file!
            (&mut stage)
            dir
            "plain"
            255
            rooted.ReplaceExisting
            rooted.FileData
            never).operation)
        (return 24))
      (unless
        (and
          (read-payload? (&mut old) (&mut buf) "original")
          (ok? (rooted.rewind! (&mut old) never))
          (read-payload? (&mut old) (&mut buf) "original"))
        (return 25))
      (rooted.inject! rooted.Query)
      (with
        ([failed (rooted.open-reader dir "plain" 255 never) rooted.drop-reader])
        (let
          [s : rooted.Status (rooted.reader-status (& failed))]
          (unless
            (and
              (ok? s.close)
              (match s.operation
                [(IoFailure) true]
                [_ false]))
            (return 39))))
      (rooted.inject! rooted.Normal)
      (with
        ([fresh (rooted.open-reader dir "plain" 255 never) rooted.drop-reader])
        (unless
          (match (rooted.read-into!
            (&mut fresh)
            (byte_buf.as-mut-bytes (&mut buf))
            0
            never)
            [(ZeroRequest) true]
            [_ false])
          (return 26))
        (unless
          (match (rooted.read-into!
            (&mut fresh)
            (byte_buf.as-mut-bytes (&mut buf))
            17
            never)
            [(ReadError (LengthMismatch)) true]
            [_ false])
          (return 27))
        (rooted.inject! rooted.ReadFailure)
        (unless
          (match (rooted.read-into!
            (&mut fresh)
            (byte_buf.as-mut-bytes (&mut buf))
            16
            never)
            [(ReadError (IoFailure)) true]
            [_ false])
          (return 37))
        (rooted.inject! rooted.Normal)
        (unless
          (read-payload? (&mut fresh) (&mut buf) "replacement")
          (return 28)))
      (unless
        (ok?
          (rooted.rename-file!
            (&mut stage)
            dir
            "renamed"
            255
            rooted.NoReplace
            rooted.Visible
            never).operation)
        (return 29))
      (with
        ([replacement
            (rooted.create-file dir "plain" 255 never)
            rooted.drop-file])
        (unless
          (ok? (finish (&mut replacement) 7).status.operation)
          (return 30)))
      (unless (marked? (rooted.remove-file! (&mut stage) never)) (return 31))))
  (with
    ([empty
        (rooted.create-directory dir "empty-dir" 255 never)
        rooted.drop-directory])
    (unless
      (ok?
        (rooted.rename-directory!
          (&mut empty)
          dir
          "moved-empty"
          255
          rooted.NoReplace
          rooted.Visible
          never).operation)
      (return 32))
    (unless (marked? (rooted.remove-directory! (&mut empty) never)) (return 33)))
  (with
    ([full (rooted.create-directory dir "full" 255 never) rooted.drop-directory])
    (with
      ([file (rooted.create-file (& full) "member" 255 never) rooted.drop-file])
      (unless (ok? (rooted.close-file! (&mut file))) (return 40)))
    (let
      [s : rooted.Status (rooted.remove-directory! (&mut full) never)]
      (unless
        (and
          (ok? s.close)
          (match s.operation
            [(NotEmpty) true]
            [_ false]))
        (return 41))))
  (with
    ([file (rooted.create-file dir "keep" 255 never) rooted.drop-file])
    (rooted.inject! rooted.DispositionFailure)
    (let
      [s : rooted.Status (rooted.remove-file! (&mut file) never)]
      (unless
        (and
          (match s.operation
            [(IoFailure) true]
            [_ false])
          (ok? s.close))
        (return 38)))
    (rooted.inject! rooted.Normal))
  0)

(define (compete [dir : (& rooted.Directory)]) : i64
  (let
    [name : String (string.int->string (fs.process-id))]
    (with
      ([source (rooted.create-file dir (& name) 255 never) rooted.drop-file])
      (unless (ok? (rooted.file-status (& source)).operation) (return 44))
      (unless
        (ok?
          (rooted.write-file!
            (&mut source)
            (byte_buf.str-as-bytes (& name))
            (string.string-length (& name))
            false
            never))
        (return 48))
      (match (rooted.rename-file!
        (&mut source)
        dir
        "elected"
        255
        rooted.NoReplace
        rooted.Visible
        never).operation
        [(Ok)
          (with
            ([marker
                (rooted.create-file dir (& name) 255 never)
                rooted.drop-file])
            (if (ok? (rooted.file-status (& marker)).operation)
              0
              45))]
        [(AlreadyExists)
          (if (marked? (rooted.remove-file! (&mut source) never))
            0
            46)]
        [(Unsupported) 47]
        [_ 34]))))

;; Source-rewrite primitives in a private subdirectory removed afterwards.
(define (status-ok? [s : rooted.Status]) : bool
  (and (ok? s.operation) (ok? s.close)))

(define (write-entry
  [dir : (& rooted.Directory)]
  [name : (& str)]
  [text : (& str)]) : bool
  (with
    ([f (rooted.create-file dir name 255 never) rooted.drop-file])
    (status-ok?
      (rooted.finish!
        (&mut f)
        (byte_buf.str-as-bytes text)
        (string.string-length text)
        false
        false
        never).status)))

(define (snapshot [dir : (& rooted.Directory)] [name : (& str)]) : rooted.SourceSnapshot
  (with
    ([r (rooted.open-reader dir name 255 never) rooted.drop-reader])
    (rooted.source-snapshot (& r) never)))

(define (finish-as
  [dir : (& rooted.Directory)]
  [name : (& str)]
  [source : (& rooted.SourceSnapshot)]) : rooted.Status
  (with
    ([f (rooted.create-file dir name 255 never) rooted.drop-file])
    (let
      [data : String "staged"]
      (rooted.finish-with-source-attributes!
        (&mut f)
        (byte_buf.str-as-bytes (& data))
        6
        source
        false
        never))))

(define (outcome-code [r : rooted.Outcome]) : i64
  (match r
    [(Ok) 1]
    [(NotFound) 2]
    [(AlreadyExists) 3]
    [(WrongKind) 4]
    [(Unsupported) 5]
    [(IdentityChanged) 6]
    [(AttributesUnsupported) 7]
    [(AttributeMismatch) 8]
    [(LockConflict) 9]
    [(Closed) 10]
    [(InvalidComponent) 11]
    [_ 0]))

(define (outcome-is? [r : rooted.Outcome] [expected : rooted.Outcome]) : bool
  (and (!= (outcome-code r) 0) (= (outcome-code r) (outcome-code expected))))

(define (missing? [dir : (& rooted.Directory)] [name : (& str)]) : bool
  (with
    ([r (rooted.open-reader dir name 255 never) rooted.drop-reader])
    (outcome-is? (rooted.reader-status (& r)).operation rooted.NotFound)))

(define (rewrite-snapshots [dir : (& rooted.Directory)]) : i64
  (unless
    (and (write-entry dir "source" "old") (write-entry dir "other" "new"))
    (return 51))
  (let
    [first : rooted.SourceSnapshot (snapshot dir "source")]
    [alias : rooted.SourceSnapshot (snapshot dir "SOURCE")]
    (unless
      (and
        (ok? (rooted.source-result (& first)))
        (= (rooted.source-length (& first)) 3)
        (= (rooted.source-links (& first)) (cast 1 : u64)))
      (return 52))
    (unless
      (and
        (rooted.source-same-file? (& first) (& alias))
        (ok? (rooted.source-compare (& first) (& alias))))
      (return 53))
    (let
      [collided : (Tuple rooted.Publication rooted.Outcome)
        (rooted.rename-entry-no-replace dir "other" dir "source")]
      (unless
        (and
          (outcome-is? (tuple-ref collided 0).operation rooted.AlreadyExists)
          (ok? (tuple-ref collided 1)))
        (return 54)))
    (with
      ([held (rooted.open-reader dir "source" 255 never) rooted.drop-reader])
      (let
        [replaced : (Tuple rooted.Publication rooted.Outcome)
          (rooted.rename-entry-replace dir "other" dir "source")]
        [buf : byte_buf.ByteBuf (byte_buf.from-string "................")]
        (unless
          (and
            (ok? (tuple-ref replaced 0).operation)
            (ok? (tuple-ref replaced 1)))
          (return 55))
        (unless (read-payload? (&mut held) (&mut buf) "old") (return 56))))
    (unless (missing? dir "other") (return 57))
    (let
      [second : rooted.SourceSnapshot (snapshot dir "source")]
      (unless
        (and
          (ok? (rooted.source-result (& second)))
          (not (rooted.source-same-file? (& first) (& second)))
          (outcome-is?
            (rooted.source-compare (& first) (& second))
            rooted.IdentityChanged))
        (return 58))))
  0)

(define (rewrite-attributes [dir : (& rooted.Directory)]) : i64
  (let
    [source : rooted.SourceSnapshot (snapshot dir "source")]
    [readonly : rooted.SourceSnapshot
      (rooted.SourceSnapshot
        rooted.Ok
        source.id
        3
        (cast 1 : u64)
        (cast 1 : u32))]
    [hidden : rooted.SourceSnapshot
      (rooted.SourceSnapshot
        rooted.Ok
        source.id
        3
        (cast 1 : u64)
        (cast 0x22 : u32))]
    (unless (status-ok? (finish-as dir "stage" (& source))) (return 59))
    (let
      [refused : rooted.Status (finish-as dir "refused" (& readonly))]
      (unless
        (and
          (outcome-is? refused.operation rooted.AttributesUnsupported)
          (ok? refused.close)
          (= (rooted.source-length (& (snapshot dir "refused"))) 0))
        (return 60)))
    (unless
      (and
        (status-ok? (finish-as dir "hidden" (& hidden)))
        (!=
          (bit-and
            (rooted.source-attributes (& (snapshot dir "hidden")))
            (cast 2 : u32))
          (cast 0 : u32)))
      (return 61))
    (rooted.inject! rooted.AttributeDrift)
    (let
      [drift : rooted.Status (finish-as dir "drift" (& source))]
      (rooted.inject! rooted.Normal)
      (unless
        (and
          (outcome-is? drift.operation rooted.AttributeMismatch)
          (ok? drift.close))
        (return 62))))
  0)

(define (rewrite-guards [dir : (& rooted.Directory)]) : i64
  (with
    ([first (rooted.guard-acquire dir "lock" 255 never) rooted.drop-guard])
    (let
      [held : rooted.Status (rooted.guard-status (& first))]
      (unless (and (ok? held.operation) (closed? held.close)) (return 63)))
    (with
      ([second (rooted.guard-acquire dir "lock" 255 never) rooted.drop-guard])
      (let
        [busy : rooted.Status (rooted.guard-status (& second))]
        [released : rooted.GuardRelease (rooted.guard-release! (&mut second))]
        (unless
          (and
            (outcome-is? busy.operation rooted.LockConflict)
            (ok? busy.close)
            (closed? released.unlock)
            (ok? released.close))
          (return 64))))
    (unless
      (status-ok? (rooted.guard-revalidate dir "lock" 255 (& first) never))
      (return 65))
    (let
      [replaced : (Tuple rooted.Publication rooted.Outcome)
        (rooted.rename-entry-replace dir "stage" dir "lock")]
      [check : rooted.Status
        (rooted.guard-revalidate dir "lock" 255 (& first) never)]
      (unless
        (and
          (ok? (tuple-ref replaced 0).operation)
          (outcome-is? check.operation rooted.IdentityChanged)
          (ok? check.close))
        (return 66)))
    (let
      [released : rooted.GuardRelease (rooted.guard-release! (&mut first))]
      (unless (and (ok? released.unlock) (ok? released.close)) (return 67))))
  (with
    ([again (rooted.guard-acquire dir "lock" 255 never) rooted.drop-guard])
    (let
      [released : rooted.GuardRelease (rooted.guard-release! (&mut again))]
      (unless
        (and
          (status-ok? (rooted.guard-status (& again)))
          (ok? released.unlock)
          (ok? released.close))
        (return 68))))
  0)

(define (rewrite-unlink [dir : (& rooted.Directory)]) : i64
  (unless (status-ok? (rooted.unlink-entry dir "drift" never)) (return 70))
  (unless
    (and (missing? dir "drift") (not (missing? dir "hidden")))
    (return 71))
  (with
    ([sub (rooted.create-directory dir "sub" 255 never) rooted.drop-directory])
    (unless (ok? (rooted.directory-status (& sub)).operation) (return 72)))
  (unless
    (and
      (outcome-is?
        (rooted.unlink-entry dir "sub" never).operation
        rooted.WrongKind)
      (outcome-is?
        (rooted.unlink-entry dir "drift" never).operation
        rooted.NotFound)
      (outcome-is? (rooted.flush-directory dir never) rooted.Unsupported)
      (ok? (rooted.publication-volume dir)))
    (return 73))
  ;; A rejected name opens nothing; a target rejected after the exact entry
  ;; was opened closes that one handle and leaves the entry in place.
  (let
    [before : i64 rooted.test-close-count]
    [unlinked : rooted.Status (rooted.unlink-entry dir "" never)]
    [renamed : (Tuple rooted.Publication rooted.Outcome)
      (rooted.rename-entry-no-replace dir "bad/name" dir "target")]
    [guard : rooted.Status
      (with
        ([g (rooted.guard-acquire dir ":lock" 255 never) rooted.drop-guard])
        (rooted.guard-status (& g)))]
    (unless
      (and
        (outcome-is? unlinked.operation rooted.InvalidComponent)
        (closed? unlinked.close)
        (outcome-is? (tuple-ref renamed 0).operation rooted.InvalidComponent)
        (closed? (tuple-ref renamed 1))
        (outcome-is? guard.operation rooted.InvalidComponent)
        (= rooted.test-close-count before))
      (return 74)))
  (let
    [before : i64 rooted.test-close-count]
    [renamed : (Tuple rooted.Publication rooted.Outcome)
      (rooted.rename-entry-replace dir "hidden" dir "a:b")]
    (unless
      (and
        (outcome-is? (tuple-ref renamed 0).operation rooted.InvalidComponent)
        (ok? (tuple-ref renamed 1))
        (= rooted.test-close-count (+ before 1))
        (not (missing? dir "hidden")))
      (return 75)))
  0)

(define (rewrite-primitives [root : (& rooted.Directory)]) : i64
  (with
    ([dir
        (rooted.create-directory root "rewrite" 255 never)
        rooted.drop-directory])
    (unless (ok? (rooted.directory-status (& dir)).operation) (return 50))
    (let
      [result : i64
        (let
          [snapshots : i64 (rewrite-snapshots (& dir))]
          (cond
            [(!= snapshots 0) snapshots]
            [else
              (let
                [attributes : i64 (rewrite-attributes (& dir))]
                (cond
                  [(!= attributes 0) attributes]
                  [else
                    (let
                      [guards : i64 (rewrite-guards (& dir))]
                      (if (= guards 0)
                        (rewrite-unlink (& dir))
                        guards))]))]))]
      [removed : rooted.Status (rooted.remove-owned-tree! (& dir) 4)]
      (cond
        [(!= result 0) result]
        [(not (rooted.status-success? removed)) 69]
        [else 0]))))

(define (main) : i64
  (with
    ([dir (rooted.open-root "." never) rooted.drop-directory])
    (unless (ok? (rooted.directory-status (& dir)).operation) (return 1))
    (let
      [result : i64 (compete (& dir))]
      (unless (= result 0) (return result)))
    (with
      ([claim (rooted.create-file (& dir) "claim" 255 never) rooted.drop-file])
      (match (rooted.file-status (& claim)).operation
        [(AlreadyExists) (return 43)]
        [(Ok) unit]
        [_ (return 2)]))
    (unless (root-tests) (return 3))
    (unless
      (and
        (rejected? (& dir) "")
        (rejected? (& dir) ".")
        (rejected? (& dir) "..")
        (rejected? (& dir) "/")
        (rejected? (& dir) "\\")
        (rejected? (& dir) ":stream")
        (rejected? (& dir) "stream:part")
        (rejected? (& dir) "plain:part")
        (rejected?
          (& dir)
          (& (byte_buf.to-string (byte_buf.push (byte_buf.new) (cast 0 : u8))))))
      (return 4))
    (with
      ([f (rooted.create-file (& dir) "CLAIM" 255 never) rooted.drop-file])
      (unless
        (match (rooted.file-status (& f)).operation
          [(AlreadyExists) true]
          [_ false])
        (return 5)))
    (with
      ([child
          (rooted.create-directory (& dir) "plain" 255 never)
          rooted.drop-directory])
      (when (ok? (rooted.directory-status (& child)).operation) (return 13)))
    (with
      ([file (rooted.create-file (& dir) "target" 255 never) rooted.drop-file])
      (when (ok? (rooted.file-status (& file)).operation) (return 14)))
    (with
      ([child
          (rooted.create-directory (& dir) "junction" 255 never)
          rooted.drop-directory])
      (when (ok? (rooted.directory-status (& child)).operation) (return 6)))
    (with
      ([child
          (rooted.create-directory (& dir) "child" 255 never)
          rooted.drop-directory])
      (unless (ok? (rooted.directory-status (& child)).operation) (return 7))
      (when (!= (fs.rename-status "child" "moved") 0) (return 8))
      (with
        ([f (rooted.create-file (& child) "é😀" 3 never) rooted.drop-file])
        (unless (ok? (rooted.file-status (& f)).operation) (return 9))
        (rooted.inject! rooted.ShortWrite)
        (let
          [r : rooted.Finished (finish (&mut f) 7)]
          (unless
            (and r.executable (ok? r.status.operation) (ok? r.status.close))
            (return 10))))
      (let
        [before : i64 rooted.test-close-count]
        (unless
          (and
            (early-return (& child))
            (= rooted.test-close-count (+ before 1))
            (no-flush (& child)))
          (return 15)))
      (unless (and (cancel-test (& child)) (io-tests (& child))) (return 11))
      (unless
        (and
          (ok? (rooted.close-directory! (&mut child)))
          (closed? (rooted.close-directory! (&mut child)))
          (closed? (rooted.publication-volume (& child))))
        (return 12)))
    (with
      ([pub (rooted.open-root "publication" never) rooted.drop-directory])
      (unless (cancelled-stage (& pub)) (return 49))
      (let
        [result : i64 (publication (& pub))]
        (unless (= result 0) (return result))))
    (let
      [result : i64 (rewrite-primitives (& dir))]
      (unless (= result 0) (return result)))
    42))