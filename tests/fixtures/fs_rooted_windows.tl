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
          (closed? (rooted.close-directory! (&mut child))))
        (return 12)))
    (with
      ([pub (rooted.open-root "publication" never) rooted.drop-directory])
      (unless (cancelled-stage (& pub)) (return 49))
      (let
        [result : i64 (publication (& pub))]
        (unless (= result 0) (return result))))
    42))