;; Boundary race contract. Before each step the fixture prints `sync N` and
;; waits for the stdin line `go`. Meanwhile the harness renames one object that
;; has no open descendants and puts a reparse point to an outside sentinel at
;; its old name: junctions at directory boundaries 1-3 and file symbolic links
;; at file boundaries 4 and 5. It also creates `peer-N` in a retained
;; directory. Retained handles must follow the renamed objects. A file symbolic
;; link must be refused by a FILE_OPEN lookup through its retained parent, and
;; every replaced name must collide on FILE_CREATE. A directory FILE_OPEN
;; through its retained parent must refuse each junction with exactly
;; UnsafeResolution. The harness peer creates are sequential. Concurrent exclusive creates are covered by the
;; two-process election scenarios in verify-fs-rooted-windows.ps1.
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
  (io.stdout-flush)
  (let
    [line : byte_buf.ByteBuf (io.stdin-read-buffer (io.stdin-read-line))]
    [count : i64 (byte_buf.len (& line))]
    [skip : i64
      (if (and
        (>= count 3)
        (= (byte_buf.get (& line) 0 (cast 0 : u8)) (cast 0xEF : u8))
        (= (byte_buf.get (& line) 1 (cast 0 : u8)) (cast 0xBB : u8))
        (= (byte_buf.get (& line) 2 (cast 0 : u8)) (cast 0xBF : u8)))
        3
        0)]
    (if (and
      (= (- count skip) 2)
      (= (byte_buf.get (& line) skip (cast 0 : u8)) (cast 103 : u8))
      (= (byte_buf.get (& line) (+ skip 1) (cast 0 : u8)) (cast 111 : u8)))
      true
      (begin
        (io.eprintln
          "sync {}: expected go, read {} byte(s), first {}"
          n
          count
          (cast (byte_buf.get (& line) 0 (cast 0 : u8)) : i64))
        false))))

;; The caller-trusted path boundary opens the final reparse point itself and refuses it.
(define (root-refused? [path : (& str)]) : bool
  (with
    ([dir (rooted.open-root path never) rooted.drop-directory])
    (match (rooted.directory-status (& dir)).operation
      [(UnsafeResolution) true]
      [_ false])))

;; A directory FILE_OPEN opens the junction itself and refuses it. Following
;; it would reach the outside directory and succeed.
(define (junction-refused? [parent : (& rooted.Directory)] [name : (& str)]) : bool
  (with
    ([dir (rooted.reopen-directory parent name 255 never) rooted.drop-directory])
    (match (rooted.directory-status (& dir)).operation
      [(UnsafeResolution) true]
      [_ false])))

;; A directory FILE_OPEN of a real directory succeeds.
(define (reopens? [parent : (& rooted.Directory)] [name : (& str)]) : bool
  (with
    ([dir (rooted.reopen-directory parent name 255 never) rooted.drop-directory])
    (ok? (rooted.directory-status (& dir)).operation)))

;; A file symbolic link is a non-directory reparse point, so only the reparse
;; refusal itself is acceptable. Following it would open the outside sentinel,
;; which the harness holds without sharing.
(define (symlink-refused? [parent : (& rooted.Directory)] [name : (& str)]) : bool
  (with
    ([reader (rooted.open-reader parent name 255 never) rooted.drop-reader])
    (match (rooted.reader-status (& reader)).operation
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

;; A swapped directory name: a refused junction on open, colliding on create.
(define (directory-swapped? [parent : (& rooted.Directory)] [name : (& str)]) : bool
  (and (junction-refused? parent name) (directory-collides? parent name)))

;; The peer was created in a retained directory, so a collision proves attachment.
(define (attached? [retained : (& rooted.Directory)] [peer : (& str)]) : bool
  (file-collides? retained peer))

;; `bmp` copies of U+00E9 followed by `wide` copies of U+1F600.
(define (component [bmp : i64] [wide : i64]) : String
  (let
    [buf : byte_buf.ByteBuf (byte_buf.new)]
    [i : i64 0]
    (while (< i bmp)
      (set! buf (byte_buf.push buf (cast 0xc3 : u8)))
      (set! buf (byte_buf.push buf (cast 0xa9 : u8)))
      (+= i 1))
    (set! i 0)
    (while (< i wide)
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

;; Write the payload that read-back? expects and flush it.
(define (write-payload! [file : (&mut rooted.File)]) : bool
  (let
    [data : String "payload"]
    (ok?
      (rooted.write-file! file (byte_buf.str-as-bytes (& data)) 7 true never))))

;; One component of exactly 255 UTF-16 units: one BMP scalar and 127
;; surrogate pairs. One more BMP scalar exceeds the budget.
(define (long-steps [d : (& rooted.Directory)]) : i64
  (let
    [long : String (component 1 127)]
    [over : String (component 2 127)]
    (with
      ([file (rooted.create-file d (& over) 255 never) rooted.drop-file])
      (unless
        (match (rooted.file-status (& file)).operation
          [(NameTooLong) true]
          [_ false])
        (return 57)))
    (with
      ([file (rooted.create-file d (& long) 255 never) rooted.drop-file])
      (unless (ok? (rooted.file-status (& file)).operation) (return 58))
      (unless (write-payload! (&mut file)) (return 59))
      (unless (ok? (rooted.close-file! (&mut file))) (return 60)))
    (if (and (read-back? d (& long)) (file-collides? d (& long)))
      0
      61)))

;; Boundaries 4 and 5 rename the open file itself: its ancestors all have an
;; open descendant, which NTFS refuses to rename.
(define (file-steps [d : (& rooted.Directory)]) : i64
  (let
    [name : String (component 1 1)]
    [long : i64 (long-steps d)]
    (unless (= long 0) (return long))
    (with
      ([file (rooted.create-file d (& name) 255 never) rooted.drop-file])
      (unless (ok? (rooted.file-status (& file)).operation) (return 62))
      (unless (sync 4) (return 63))
      (unless
        (and
          (symlink-refused? d (& name))
          (file-collides? d (& name))
          (attached? d "peer-4"))
        (return 64))
      (unless (write-payload! (&mut file)) (return 65))
      (unless (sync 5) (return 66))
      (unless
        (and
          (symlink-refused? d "F.4")
          (file-collides? d "F.4")
          (attached? d "peer-5"))
        (return 67))
      (unless (ok? (rooted.close-file! (&mut file))) (return 68)))
    (if (read-back? d "F.5")
      42
      69)))

(define (main) : i64
  (with
    ([root (rooted.open-root "R" never) rooted.drop-directory])
    (unless (ok? (rooted.directory-status (& root)).operation) (return 50))
    (unless (sync 1) (return 51))
    (unless
      (and
        (root-refused? "R")
        (directory-swapped? (& root) "S")
        (attached? (& root) "peer-1"))
      (return 52))
    (with
      ([c
          (rooted.create-directory (& root) "C" 255 never)
          rooted.drop-directory])
      (unless
        (and
          (ok? (rooted.directory-status (& c)).operation)
          (reopens? (& root) "C"))
        (return 53))
      (unless
        (and
          (sync 2)
          (directory-swapped? (& root) "C")
          (attached? (& c) "peer-2"))
        (return 54))
      (with
        ([d (rooted.create-directory (& c) "D" 255 never) rooted.drop-directory])
        (unless (ok? (rooted.directory-status (& d)).operation) (return 55))
        (unless
          (and
            (sync 3)
            (directory-swapped? (& c) "D")
            (attached? (& d) "peer-3"))
          (return 56))
        (file-steps (& d))))))