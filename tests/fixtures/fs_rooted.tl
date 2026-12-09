;; One caller for both native targets. The runner gives each pair a fresh tree.
(import stdlib.byte_buf)
(import stdlib.fs)
(import stdlib.fs_rooted as rooted)
(import stdlib.io)
(import stdlib.string)
(cfg linux (import stdlib.fs_rooted_linux as native))
(cfg windows (import stdlib.fs_rooted_windows as native))

(define (cancel) : bool
  true)

(define (close-count) : i64
  (cfg
    windows
    native.test-close-count
    (native.linux-rooted-test-call-count
      native.fs-linux-rooted-syscall-kind-close)))

(define (closed? [outcome : rooted.Outcome]) : bool
  (match outcome
    [(Closed) true]
    [_ false]))

(define (write-file
  [file : (&mut rooted.File)]
  [length : i64]
  [executable : bool]
  [cancel-check : (-> bool)]) : rooted.Finished
  (let
    [contents : String "payload"]
    (rooted.finish!
      file
      (byte_buf.str-as-bytes (& contents))
      length
      executable
      true
      cancel-check)))

(define (no-write [dir : (& rooted.Directory)]) : bool
  (with
    ([file
        (rooted.create-file dir "early" rooted.never-cancelled)
        rooted.drop-file])
    (return (rooted.ok? (rooted.file-status (& file)).operation))))

(define (finish-tests [dir : (& rooted.Directory)]) : i64
  (let
    [before : i64 (close-count)]
    (with
      ([file
          (rooted.create-file dir "length" rooted.never-cancelled)
          rooted.drop-file])
      (let
        [r : rooted.Finished
          (write-file (&mut file) 8 false rooted.never-cancelled)]
        (unless
          (and
            (rooted.ok? r.status.close)
            (match r.status.operation
              [(LengthMismatch) true]
              [_ false])
            (match (rooted.file-status (& file)).operation
              [(LengthMismatch) true]
              [_ false])
            (closed? (rooted.close-file! (&mut file))))
          (return 11))))
    (with
      ([file
          (rooted.create-file dir "cancelled" rooted.never-cancelled)
          rooted.drop-file])
      (let
        [r : rooted.Finished (write-file (&mut file) 7 false cancel)]
        (unless
          (and
            (match r.status.operation
              [(Cancelled) true]
              [_ false])
            (rooted.ok? r.status.close))
          (return 12))))
    (with
      ([file
          (rooted.create-file dir "fault" rooted.never-cancelled)
          rooted.drop-file])
      (unless (rooted.ok? (rooted.file-status (& file)).operation) (return 13))
      (cfg
        windows
        (native.inject! native.FlushAndClose)
        (native.linux-rooted-test-fail-on!
          native.fs-linux-rooted-syscall-kind-close
          (+ (close-count) 1)
          5))
      (let
        [r : rooted.Finished
          (write-file (&mut file) 8 false rooted.never-cancelled)]
        (cfg windows (native.inject! native.Normal))
        (unless
          (and
            (match r.status.operation
              [(LengthMismatch) true]
              [_ false])
            (match r.status.close
              [(CloseFailure) true]
              [_ false])
            (closed?
              (write-file (&mut file) 7 false rooted.never-cancelled).status.operation))
          (return 14))))
    (with
      ([file
          (rooted.create-file dir "unfinished" rooted.never-cancelled)
          rooted.drop-file])
      (unless
        (and
          (rooted.ok? (rooted.file-status (& file)).operation)
          (rooted.ok? (rooted.close-file! (&mut file)))
          (closed? (rooted.close-file! (&mut file))))
        (return 19)))
    (unless (and (no-write dir) (= (close-count) (+ before 5))) (return 15))
    0))

(define (component-tests [dir : (& rooted.Directory)]) : i64
  (let
    [contents : byte_buf.ByteBuf
      (byte_buf.push
        (byte_buf.push (byte_buf.new) (cast 65 : u8))
        (cast 255 : u8))]
    [invalid : String (byte_buf.to-string contents)]
    [long : byte_buf.ByteBuf (byte_buf.with-capacity 256)]
    [index : i64 0]
    (while (< index 256)
      (set! long (byte_buf.push long (cast 65 : u8)))
      (+= index 1))
    (with
      ([file
          (rooted.create-file dir (& invalid) rooted.never-cancelled)
          rooted.drop-file])
      (unless
        (match (rooted.file-status (& file)).operation
          [(InvalidUtf8 offset) (= offset 1)]
          [_ false])
        (return 16)))
    (let
      [long-name : String (byte_buf.to-string long)]
      (with
        ([child
            (rooted.create-directory dir (& long-name) rooted.never-cancelled)
            rooted.drop-directory])
        (unless
          (match (rooted.directory-status (& child)).operation
            [(NameTooLong) true]
            [_ false])
          (return 17)))
      (cfg
        linux
        (with
          ([root
              (rooted.open-root (& long-name) rooted.never-cancelled)
              rooted.drop-directory])
          (unless
            (match (rooted.directory-status (& root)).operation
              [(NameTooLong) true]
              [_ false])
            (return 20)))))
    (with
      ([file
          (rooted.create-file dir "leaf:part" rooted.never-cancelled)
          rooted.drop-file])
      (unless
        (match (rooted.file-status (& file)).operation
          [(InvalidComponent) true]
          [_ false])
        (return 18)))
    0))

(define (contents-match? [path : (& str)] [expected : (& str)]) : bool
  (match (io.try-read-file path)
    [(OkIoBytes bytes)
      (let
        [contents : String (byte_buf.to-string bytes)]
        (string.eq (& contents) expected))]
    [(ErrIoBytes _) false]))

(define (parent-identity-tests
  [claim : (& rooted.Directory)]
  [original : (& rooted.Directory)]) : i64
  (when (!= (fs.rename-status "claim/child" "claim/intermediate") 0) (return 3))
  (with
    ([replacement
        (rooted.create-directory claim "child" rooted.never-cancelled)
        rooted.drop-directory])
    (unless
      (rooted.ok? (rooted.directory-status (& replacement)).operation)
      (return 21))
    (when
      (!= (fs.rename-status "claim/intermediate" "claim/moved") 0)
      (return 22))
    ;; The former name still belongs to the replacement when the first caller creates.
    (with
      ([first
          (rooted.create-file original "regular" rooted.never-cancelled)
          rooted.drop-file])
      (when (!= (fs.rename-status "claim/child" "claim/second") 0) (return 23))
      (with
        ([second
            (rooted.create-file
              (& replacement)
              "regular"
              rooted.never-cancelled)
            rooted.drop-file])
        (let
          [r : rooted.Finished
            (write-file (&mut first) 7 false rooted.never-cancelled)]
          (unless (and (rooted.finished? r) (not r.executable)) (return 6)))
        (let
          [data : String "second owner"]
          [bytes (byte_buf.str-as-bytes (& data))]
          (unless
            (rooted.finished?
              (rooted.finish!
                (&mut second)
                bytes
                (length bytes)
                false
                true
                rooted.never-cancelled))
            (return 24))))))
  (if (and
    (contents-match? "claim/moved/regular" "payload")
    (contents-match? "claim/second/regular" "second owner"))
    0
    25))

(define (materialize
  [claim : (& rooted.Directory)]
  [dir : (& rooted.Directory)]) : i64
  (let
    [code (parent-identity-tests claim dir)]
    (unless (= code 0) (return code)))
  (with
    ([file
        (rooted.create-file dir "é😀" rooted.never-cancelled)
        rooted.drop-file])
    (unless (rooted.ok? (rooted.file-status (& file)).operation) (return 4))
    (cfg
      windows
      (native.inject! native.ShortWrite)
      (native.linux-rooted-test-set-write-max! 2))
    (let
      [r : rooted.Finished
        (write-file (&mut file) 7 true rooted.never-cancelled)]
      (cfg
        windows
        (native.inject! native.Normal)
        (native.linux-rooted-test-set-write-max! 0))
      (unless (and (rooted.finished? r) r.executable) (return 5))))
  (let
    [component-code : i64 (component-tests dir)]
    (unless (= component-code 0) (return component-code)))
  (finish-tests dir))

;; True when `name` still names the retained `dir`.
(define (identity?
  [parent : (& rooted.Directory)]
  [name : (& str)]
  [dir : (& rooted.Directory)]) : bool
  (let
    [status : rooted.Status (rooted.directory-at parent name dir)]
    (and (rooted.ok? status.operation) (rooted.ok? status.close))))

;; True when `name` names a directory other than the retained `dir`.
(define (foreign?
  [parent : (& rooted.Directory)]
  [name : (& str)]
  [dir : (& rooted.Directory)]) : bool
  (let
    [status : rooted.Status (rooted.directory-at parent name dir)]
    (and
      (match status.operation
        [(UnsafeResolution) true]
        [_ false])
      (rooted.ok? status.close))))

(define (unsafe-resolution? [outcome : rooted.Outcome]) : bool
  (match outcome
    [(UnsafeResolution) true]
    [_ false]))

(define (absent? [path : (& str)]) : bool
  (match (fs.try-file-kind-no-follow path)
    [(ErrFsFileKind (IoNotFound _)) true]
    [_ false]))

(cfg
  windows
  (unsafe
    (extern (set-cwd [path : (Ptr u8)]) : i32 (:symbol "SetCurrentDirectoryA"))))

(cfg
  windows
  (define (population-tests [root : (& rooted.Directory)]) : i64
    (let
      [rollback : rooted.Outcome rooted.Closed]
      (with
        ([stage
            (rooted.create-population-directory
              root
              "stage"
              (&mut rollback)
              rooted.never-cancelled)
            rooted.drop-directory])
        (unless
          (rooted.ok? (rooted.directory-status (& stage)).operation)
          (return 50))
        (unsafe
          (when
            (= (set-cwd (io.array-const-ptr (io.c-string "stage"))) 0)
            (return 51))
          (when
            (= (set-cwd (io.array-const-ptr (io.c-string ".."))) 0)
            (return 52)))
        (with
          ([nested
              (rooted.create-directory
                (& stage)
                "nested"
                rooted.never-cancelled)
              rooted.drop-directory])
          (unless
            (and
              (rooted.ok? (rooted.directory-status (& nested)).operation)
              (no-write (& nested)))
            (return 53)))
        (unless (identity? root "stage" (& stage)) (return 62))
        ;; Leave a different physical directory at the original name. Both
        ;; mutations must operate on the retained object after the move.
        (when (!= (fs.rename-status "stage" "relocated") 0) (return 54))
        (with
          ([peer
              (rooted.create-directory root "stage" rooted.never-cancelled)
              rooted.drop-directory])
          (unless
            (and
              (rooted.ok? (rooted.directory-status (& peer)).operation)
              (no-write (& peer)))
            (return 55)))
        (unless
          (and
            (foreign? root "stage" (& stage))
            (identity? root "relocated" (& stage)))
          (return 63))
        (let
          [published : rooted.Mutation
            (rooted.publish-directory!
              root
              "stage"
              (&mut stage)
              root
              "published"
              rooted.never-cancelled)]
          (unless
            (and (rooted.ok? published.operation) (rooted.ok? published.close))
            (return 56)))
        (unless (io.file-exists? "published/nested/early") (return 57))
        (let
          [cleared : rooted.Status
            (rooted.remove-owned-tree! root "stage" (&mut stage))]
          (unless
            (and (rooted.ok? cleared.operation) (rooted.ok? cleared.close))
            (return 58)))
        (unless (rooted.ok? (rooted.close-directory! (&mut stage))) (return 59))
        (if (and
          (io.file-exists? "stage/early")
          (match (fs.try-file-kind-no-follow "published")
            [(ErrFsFileKind (IoNotFound _)) true]
            [_ false]))
          0
          60)))))

(cfg
  linux
  (define (population-tests [root : (& rooted.Directory)]) : i64
    (let
      [rollback : rooted.Outcome rooted.Closed]
      (native.linux-rooted-test-reset!)
      (native.linux-rooted-test-fail-on!
        native.fs-linux-rooted-syscall-kind-fchmod
        1
        5)
      (with
        ([stage
            (rooted.create-population-directory
              root
              "stage"
              (&mut rollback)
              rooted.never-cancelled)
            rooted.drop-directory])
        (unless
          (and
            (not (rooted.ok? (rooted.directory-status (& stage)).operation))
            (rooted.ok? rollback)
            (absent? "stage"))
          (return 61)))
      (publication-tests root))))

;; Linux publication renames by name, so a swapped source is refused before
;; the rename, and a source swapped after that check is moved back.
(cfg
  linux
  (define (publication-tests [root : (& rooted.Directory)]) : i64
    (let
      [rollback : rooted.Outcome rooted.Closed]
      (native.linux-rooted-test-reset!)
      (with
        ([stage
            (rooted.create-population-directory
              root
              "stage"
              (&mut rollback)
              rooted.never-cancelled)
            rooted.drop-directory])
        (unless
          (and
            (rooted.ok? (rooted.directory-status (& stage)).operation)
            (identity? root "stage" (& stage)))
          (return 62))
        (when (!= (fs.rename-status "stage" "relocated") 0) (return 63))
        (with
          ([peer
              (rooted.create-directory root "stage" rooted.never-cancelled)
              rooted.drop-directory])
          (unless
            (rooted.ok? (rooted.directory-status (& peer)).operation)
            (return 64)))
        (unless
          (and
            (foreign? root "stage" (& stage))
            (identity? root "relocated" (& stage)))
          (return 65))
        (let
          [refused : rooted.Mutation
            (rooted.publish-directory!
              root
              "stage"
              (&mut stage)
              root
              "published"
              rooted.never-cancelled)]
          (unless
            (and (unsafe-resolution? refused.operation) (absent? "published"))
            (return 66)))
        ;; The hook moves the checked source to publish-original and leaves
        ;; a new directory at relocated before the rename.
        (native.linux-rooted-test-enable-publish-swap!)
        (let
          [swapped : rooted.Mutation
            (rooted.publish-directory!
              root
              "relocated"
              (&mut stage)
              root
              "published"
              rooted.never-cancelled)]
          (unless
            (and
              (native.linux-rooted-test-publish-swap-ok?)
              (unsafe-resolution? swapped.operation)
              (absent? "published")
              (io.file-exists? "relocated")
              (identity? root "publish-original" (& stage)))
            (return 67)))
        (let
          [published : rooted.Mutation
            (rooted.publish-directory!
              root
              "publish-original"
              (&mut stage)
              root
              "published"
              rooted.never-cancelled)]
          (unless
            (and
              (rooted.ok? published.operation)
              (rooted.ok? published.close)
              (identity? root "published" (& stage))
              (absent? "publish-original"))
            (return 68)))
        (if (rooted.ok? (rooted.close-directory! (&mut stage)))
          0
          69)))))

(define (main) : i64
  (with
    ([root (rooted.open-root "." rooted.never-cancelled) rooted.drop-directory])
    (unless
      (rooted.ok? (rooted.directory-status (& root)).operation)
      (return 1))
    (if (string.eq (io.arg 1) "file")
      (with
        ([file
            (rooted.create-file (& root) "claim" rooted.never-cancelled)
            rooted.drop-file])
        (match (rooted.file-status (& file)).operation
          [(AlreadyExists) 43]
          [(Ok)
            (let
              [r : rooted.Finished
                (write-file (&mut file) 7 false rooted.never-cancelled)]
              (if (rooted.finished? r)
                42
                7))]
          [_ 2]))
      (with
        ([child
            (rooted.create-directory (& root) "claim" rooted.never-cancelled)
            rooted.drop-directory])
        (match (rooted.directory-status (& child)).operation
          [(AlreadyExists) 43]
          [(Ok)
            (let
              [code : i64
                (with
                  ([nested
                      (rooted.create-directory
                        (& child)
                        "child"
                        rooted.never-cancelled)
                      rooted.drop-directory])
                  (unless
                    (rooted.ok? (rooted.directory-status (& nested)).operation)
                    (return 9))
                  (materialize (& child) (& nested)))]
              (unless (= code 0) (return code))
              (let
                [population-code : i64 (population-tests (& root))]
                (unless (= population-code 0) (return population-code)))
              (if (and
                (rooted.ok? (rooted.close-directory! (&mut child)))
                (closed? (rooted.close-directory! (&mut child))))
                42
                8))]
          [_ 2])))))