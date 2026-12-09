(import stdlib.str_cat)
(import stdlib.byte_buf)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as task)

(define starting : i64
  0)
(define opened : i64
  0)

;; Both independent clients enter their first open together, then keep
;; both results live until the other's open (successful or failed) returns.
(unsafe
  (define (meet [word : (MutPtr i64)]) : unit
    (unsafe
      (atomic-add! word 1)
      (while (< (atomic-load word) 2)
        unit))))

(define (ok? [result : io.ResultIoUnit]) : bool
  (match result
    [(OkIoUnit) true]
    [(ErrIoUnit _) false]))

(define (write-one
  [path : (& path str)]
  [payload : (& payload str)]
  [first : bool]) : bool
  (let
    [result : io.ResultIoFile (io.file-open path io.OpenWriteTruncate)]
    (when
      first
      (unsafe
        (meet (ptr-addr-of opened))))
    (match result
      [(ErrIoFile _) false]
      [(OkIoFile handle)
        (let
          [written : bool
            (ok? (io.file-write (& handle) (byte_buf.str-as-bytes payload)))]
          [closed : bool (ok? (io.file-close handle))]
          (and written closed))])))

(define (read-one [path : (& path str)] [payload : (& payload str)]) : bool
  (match (io.file-open path io.OpenRead)
    [(ErrIoFile _) false]
    [(OkIoFile handle)
      (let
        [matched : bool
          (match (io.file-read-chunk (& handle) 64)
            [(OkIoRead read)
              (and
                (not read.eof)
                (string.eq
                  (byte_buf.to-string (io.file-read-bytes read))
                  payload))]
            [(ErrIoRead _) false])]
        [eof : bool
          (match (io.file-read-chunk (& handle) 1)
            [(OkIoRead read) (io.file-read-eof? read)]
            [(ErrIoRead _) false])]
        [closed : bool (ok? (io.file-close handle))]
        (and matched eof closed))]))

(define (client
  [path : (& path str)]
  [payload : (& payload str)]
  [missing : (& missing str)]) : i64
  (unsafe
    (meet (ptr-addr-of starting)))
  (let
    [i : i64 0]
    (while (< i 540)
      (with-scratch
        (unless (write-one path payload (= i 0)) (return 1))
        (unless (read-one path payload) (return 2))
        (match (io.file-open missing io.OpenRead)
          [(ErrIoFile error) (unless (io.error-not-found? error) (return 3))]
          [(OkIoFile handle)
            (io.file-close handle)
            (return 4)]))
      (+= i 1))
    42))

(define (run-client [side : String]) : i64
  (let
    [pid : String (string.int->string (fs.process-id))]
    [path : String (str_cat.str-cat "target/tl-io-registry-" pid "-" side)]
    [missing : String (str_cat.str-cat path "-missing")]
    [result : i64 (client (& path) (& side) (& missing))]
    (fs.try-remove-file-if-exists (& path))
    result))

(define (main) : i64
  (match (task.spawn
    (lambda () : i64
      (run-client "alpha")))
    [(task.I64SpawnErr _) 1]
    [(task.I64SpawnOk worker)
      (let
        [local : i64 (run-client "beta")]
        (match (task.join worker)
          [(task.I64JoinOk other)
            (if (= local 42)
              other
              local)]
          [(task.I64JoinErr _) 5]))]))