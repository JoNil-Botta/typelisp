;; Boundary race contract. Before each step the fixture prints `sync N` and
;; waits for one stdin line. Meanwhile the harness moves the live directory and
;; puts a junction or directory symlink to an outside sentinel at its old name.
;; It also exclusively creates `peer-N` in the moved directory. Retained handles
;; must follow the moved objects, and the reparse names must never be opened or
;; reused.
(import stdlib.fs_rooted_windows as rooted)
(import stdlib.byte_buf)
(import stdlib.io)

(define (never) : bool
  false)

(define (ok? [r : rooted.Outcome]) : bool
  (match r
    [(Ok) true]
    [_ false]))

(define (exists? [r : rooted.Outcome]) : bool
  (match r
    [(AlreadyExists) true]
    [_ false]))

(define (sync [n : i64]) : bool
  (io.println "sync {}" n)
  (let
    [line : io.StdinRead (io.stdin-read-line)]
    (not (io.stdin-read-eof? (& line)))))

;; The caller-trusted path boundary opens the final reparse point itself and refuses it.
(define (root-refused? [path : (& str)]) : bool
  (with
    ([dir (rooted.open-root path never) rooted.drop-directory])
    (match (rooted.directory-status (& dir)).operation
      [(UnsafeResolution) true]
      [_ false])))

(define (directory-collides? [parent : (& rooted.Directory)] [name : (& str)]) : bool
  (with
    ([dir (rooted.create-directory parent name 255 never) rooted.drop-directory])
    (exists? (rooted.directory-status (& dir)).operation)))

(define (file-collides? [parent : (& rooted.Directory)] [name : (& str)]) : bool
  (with
    ([file (rooted.create-file parent name 255 never) rooted.drop-file])
    (exists? (rooted.file-status (& file)).operation)))

;; The peer was created in the moved directory, so a collision proves attachment.
(define (boundary
  [n : i64]
  [swapped : (& str)]
  [retained : (& rooted.Directory)]
  [peer : (& str)]) : bool
  (and (sync n) (root-refused? swapped) (file-collides? retained peer)))

;; `bmp` copies of U+00E9 followed by 127 copies of U+1F600.
(define (long-name [bmp : i64]) : String
  (let
    [buf : byte_buf.ByteBuf (byte_buf.new)]
    [i : i64 0]
    (while (< i bmp)
      (set! buf (byte_buf.push buf (cast 0xc3 : u8)))
      (set! buf (byte_buf.push buf (cast 0xa9 : u8)))
      (+= i 1))
    (set! i 0)
    (while (< i 127)
      (set! buf (byte_buf.push buf (cast 0xf0 : u8)))
      (set! buf (byte_buf.push buf (cast 0x9f : u8)))
      (set! buf (byte_buf.push buf (cast 0x98 : u8)))
      (set! buf (byte_buf.push buf (cast 0x80 : u8)))
      (+= i 1))
    (byte_buf.to-string buf)))

(define (read-back? [dir : (& rooted.Directory)] [name : (& str)]) : bool
  (with
    ([reader (rooted.open-reader dir name 255 never) rooted.drop-reader])
    (let
      [buf : byte_buf.ByteBuf (byte_buf.from-string "................")]
      (and
        (match (rooted.read-into!
          (&mut reader)
          (byte_buf.as-mut-bytes (&mut buf))
          16
          never)
          [(Progress n) (= n 7)]
          [_ false])
        (= (byte_buf.get (& buf) 0 (cast 0 : u8)) (cast 112 : u8))
        (= (byte_buf.get (& buf) 6 (cast 0 : u8)) (cast 100 : u8))))))

(define (file-steps
  [root : (& rooted.Directory)]
  [c : (& rooted.Directory)]
  [d : (& rooted.Directory)]) : i64
  (let
    [name : String (long-name 1)]
    [over : String (long-name 2)]
    (with
      ([file (rooted.create-file d (& over) 255 never) rooted.drop-file])
      (unless
        (match (rooted.file-status (& file)).operation
          [(NameTooLong) true]
          [_ false])
        (return 56)))
    (with
      ([file (rooted.create-file d (& name) 255 never) rooted.drop-file])
      (unless (ok? (rooted.file-status (& file)).operation) (return 57))
      (unless
        (and (boundary 4 "R.1/C.2" c "peer-4") (directory-collides? root "C.2"))
        (return 58))
      (let
        [data : String "payload"]
        (unless
          (ok?
            (rooted.write-file!
              (&mut file)
              (byte_buf.str-as-bytes (& data))
              7
              true
              never))
          (return 59)))
      (unless
        (and (boundary 5 "R.1/C.4/D.3" d "peer-5") (file-collides? c "D.3"))
        (return 60))
      (unless (ok? (rooted.close-file! (&mut file))) (return 61)))
    (if (read-back? d (& name))
      42
      62)))

(define (main) : i64
  (with
    ([root (rooted.open-root "R" never) rooted.drop-directory])
    (unless (ok? (rooted.directory-status (& root)).operation) (return 50))
    (unless (boundary 1 "R" (& root) "peer-1") (return 51))
    (with
      ([c
          (rooted.create-directory (& root) "C" 255 never)
          rooted.drop-directory])
      (unless (ok? (rooted.directory-status (& c)).operation) (return 52))
      (unless
        (and
          (boundary 2 "R.1/C" (& c) "peer-2")
          (directory-collides? (& root) "C"))
        (return 53))
      (with
        ([d (rooted.create-directory (& c) "D" 255 never) rooted.drop-directory])
        (unless (ok? (rooted.directory-status (& d)).operation) (return 54))
        (unless
          (and
            (boundary 3 "R.1/C.2/D" (& d) "peer-3")
            (directory-collides? (& c) "D"))
          (return 55))
        (file-steps (& root) (& c) (& d))))))