;; Native API contract. The shell supplies an isolated working directory,
;; a fixed junction, an ordinary directory and two independent callers.
(import stdlib.fs_rooted_windows as rooted)
(import stdlib.byte_buf)
(import stdlib.fs)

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

(define (cancel-after-create) : bool
  (+= polls 1)
  (= polls 2))

(define (cancel-test [dir : (& rooted.Directory)]) : bool
  (let
    [count : i64 rooted.test-close-count]
    (with
      ([f
          (rooted.create-file dir "cancel" 255 cancel-after-create)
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
        [result : rooted.Finished (finish (&mut f) 7)]
        (unless
          (and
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

(define (main) : i64
  (with
    ([dir (rooted.open-root "." never) rooted.drop-directory])
    (unless (ok? (rooted.directory-status (& dir)).operation) (return 1))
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
    42))