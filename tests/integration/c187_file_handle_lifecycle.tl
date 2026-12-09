;; FileHandle lifecycle: a with-binding, an early return, nested owners and an
;; explicit close each release the host file exactly once, so the process
;; ends every phase with its starting descriptor count.
(import stdlib.byte_buf)
(import stdlib.fs)
(import stdlib.io)

(cfg
  (not windows)
  (define (open-fds) : i64
    (match (fs.try-read-dir "/proc/self/fd")
      [(OkIoStringVector names) (fs.string-vector-len (& names))]
      [_ -1])))

(define (open-count) : i64
  (cfg windows 0 (open-fds)))

(define (read-one [handle : (& handle io.FileHandle)]) : i64
  (with-arena
    scratch
    (match (io.file-read-chunk handle 1)
      [(OkIoRead chunk)
        (if (= (byte_buf.len (& chunk.bytes)) 1)
          (cast (byte_buf.ref (& chunk.bytes) 0) : i64)
          -1)]
      [(ErrIoRead _) -2])))

(define (close-quietly [handle : io.FileHandle]) : unit
  (match (io.file-close handle)
    [(OkIoUnit) unit]
    [(ErrIoUnit _) (io.panic "close")]))

;; The with-binding closes the handle when its body ends.
(define (with-binding [path : (& path str)]) : i64
  (match (io.file-open path io.OpenRead)
    [(ErrIoFile _) -3]
    [(OkIoFile opened)
      (with ([handle opened close-quietly]) (read-one (& handle)))]))

;; Returning from inside a with body still runs the binding's cleanup.
(define (early-return [path : (& path str)] [stop : bool]) : i64
  (match (io.file-open path io.OpenRead)
    [(ErrIoFile _) -3]
    [(OkIoFile opened)
      (with
        ([handle opened close-quietly])
        (when stop (return (read-one (& handle))))
        0)]))

(defstruct Pair
  (:cleanup close-pair)
  (first io.FileHandle (:owned))
  (second io.FileHandle (:owned)))

;; An owner holding two handles closes both through its generated cleanup.
(define (nested [path : (& path str)]) : i64
  (match (io.file-open path io.OpenRead)
    [(ErrIoFile _) -3]
    [(OkIoFile first)
      (match (io.file-open path io.OpenRead)
        [(ErrIoFile _)
          (close-quietly first)
          -3]
        [(OkIoFile second)
          (with
            ([pair (Pair first second) close-pair])
            (+ (read-one (& pair.first)) (read-one (& pair.second))))])]))

(define (main) : i64
  (match (fs.try-create-temp-dir "typelisp-c187-handle")
    [(ErrIoString _) 1]
    [(OkIoString directory)
      (let
        [path : String (fs.path-join (& directory) "data")]
        (io.write-file (& path) (byte_buf.str-as-bytes "*"))
        (let
          [baseline (open-count)]
          (when (< baseline 0) (return 2))
          (unless (= (with-binding (& path)) 42) (return 3))
          (unless (= (open-count) baseline) (return 4))
          (unless (= (early-return (& path) true) 42) (return 5))
          (unless (= (open-count) baseline) (return 6))
          (unless (= (early-return (& path) false) 0) (return 7))
          (unless (= (open-count) baseline) (return 8))
          (unless (= (nested (& path)) 84) (return 9))
          (unless (= (open-count) baseline) (return 10))
          (unless (= (fs.remove-file-status (& path)) 0) (return 11))
          (unless (= (fs.remove-dir-status (& directory)) 0) (return 12))
          42))]))