;# Windows rooted staging, independent reads, publication and exact cleanup. The selected prefix is caller-trusted.
;# Every subsequent name is a single component relative to an owned directory.
;#
;# ```typelisp
;# (import stdlib.fs_rooted_windows as rooted)
;# (define (main) : i64
;#   (match (rooted.wide-name "A" true 1)
;#     [(Encoded units) (if (= (array-length units) 1) 42 1)]
;#     [_ 1]))
;# ```
(import stdlib.byte_buf)
(import stdlib.fs)
(cfg windows (import stdlib.io))
(import stdlib.string)
(import stdlib.string_utf8)

;: Stable acquisition and I/O results. InvalidUtf8 carries the decoder failure byte offset.
(defenum Outcome
  (Ok)
  (InvalidComponent)
  (InvalidUtf8 i64)
  (NameTooLong)
  (NotFound)
  (AlreadyExists)
  (UnsafeResolution)
  (WrongKind)
  (PermissionDenied)
  (Unsupported)
  (IoFailure)
  (Cancelled)
  (LengthMismatch)
  (WriteFailure)
  (FlushFailure)
  (CloseFailure)
  (Closed)
  (NotAttempted)
  (SharingViolation)
  (ReadOnly)
  (CrossVolume)
  (NotEmpty)
  (DispositionMarked))

;: Operation and close results. Closed in the close slot means no close was attempted.
(defstruct Status
  (operation Outcome)
  (close Outcome))

;: Completion result and the caller’s executable inventory intent.
(defstruct Finished
  (status Status)
  (executable bool))

;: Validate first, then allocate exactly the counted UTF-16 storage in the
;: current arena. A counted child name has no terminator. CreateFileW needs one.
(defenum WideName
  (Encoded (__tl_dyn-array u16))
  (Rejected Outcome))

;: Count and encode a component or a terminated root path within a UTF-16 unit budget.
(define (wide-name [text : (& str)] [component : bool] [budget : i64]) : WideName
  (let
    [n : i64 (string.string-length text)]
    [limit : i64
      (if (< budget 32767)
        budget
        32767)]
    [units : i64 0]
    [offset : i64 0]
    (when
      (or
        (= n 0)
        (and component (or (string.eq text ".") (string.eq text ".."))))
      (return (Rejected InvalidComponent)))
    (when (or (< limit 1) (> n (* limit 3))) (return (Rejected NameTooLong)))
    (while (< offset n)
      (match (string_utf8.decode-at text offset)
        [(Scalar scalar next)
          (let
            [v : i64 (cast scalar.value : i64)]
            (when
              (or (= v 0) (and component (or (= v 47) (= v 92) (= v 58))))
              (return (Rejected InvalidComponent)))
            (+=
              units
              (if (> v 0xffff)
                2
                1))
            (when (> units limit) (return (Rejected NameTooLong)))
            (set! offset next))]
        [(Error error) (return (Rejected (InvalidUtf8 error.failure-offset)))]
        [(End) (return (Rejected InvalidComponent))]))
    (let
      [out : (__tl_dyn-array u16)
        (__tl_make-array
          u16
          (+
            units
            (if component
              0
              1)))]
      [index : i64 0]
      (set! offset 0)
      (while (< offset n)
        (match (string_utf8.decode-at text offset)
          [(Scalar scalar next)
            (let
              [v : i64 (cast scalar.value : i64)]
              (if (<= v 0xffff)
                (set! (array-ref out index) (cast v : u16))
                (let
                  [pair : i64 (- v 0x10000)]
                  (set!
                    (array-ref out index)
                    (cast (+ 0xd800 (shr pair 10)) : u16))
                  (+= index 1)
                  (set!
                    (array-ref out index)
                    (cast (+ 0xdc00 (bit-and pair 1023)) : u16))))
              (+= index 1)
              (set! offset next))]
          [(Error error) (return (Rejected (InvalidUtf8 error.failure-offset)))]
          [(End) (return (Rejected InvalidComponent))]))
      (unless component (set! (array-ref out units) (cast 0 : u16)))
      (Encoded out))))

;: Active-arena ownership state. Only this module can inspect the native handle.
(defstruct HandleState
  (:opaque)
  (handle i64)
  (owned-child bool)
  (status Status))

;: Move-only handle to a verified root or newly created directory.
(defstruct Directory
  (:cleanup drop-directory)
  (state (MutPtr HandleState) (:opaque) (:cleanup drop-state)))

;: Move-only handle to an exclusively created regular file.
(defstruct File
  (:cleanup drop-file)
  (state (MutPtr HandleState) (:opaque) (:cleanup drop-state)))

;: Independent verified reader. It carries no mutation authority.
(defstruct Reader
  (:cleanup drop-reader)
  (state (MutPtr HandleState) (:opaque) (:cleanup drop-state)))

(unsafe
  (define (new-state [handle : i64] [result : Outcome]) : (MutPtr HandleState)
    (let
      [memory : (__tl_dyn-array HandleState) (__tl_make-array HandleState 1)]
      (set!
        (array-ref memory 0)
        (HandleState handle false (Status result Closed)))
      (unsafe
        (__tl_array-data memory)))))

(cfg
  rooted-windows-test
  (define test-close-count : i64
    0))

(cfg
  rooted-windows-test
  (defenum TestFault
    (Normal)
    (Query)
    (ShortWrite)
    (ZeroWrite)
    (ReadFailure)
    (RenameFailure)
    (DispositionFailure)
    (FlushAndClose)))

(cfg
  rooted-windows-test
  (define test-fault : TestFault
    Normal))

(cfg
  rooted-windows-test
  (define (inject! [fault : TestFault]) : unit
    (set! test-fault fault)))

;: Map a captured Win32 error before any other OS call. A failing I/O step
;: keeps its own fallback category when Windows provides no finer reason.
(define (win32-outcome [code : i32] [fallback : Outcome]) : Outcome
  (let
    [n : i64 (cast code : i64)]
    (cond
      [(or (= n 2) (= n 3)) NotFound]
      [(or (= n 80) (= n 183)) AlreadyExists]
      [(= n 5) PermissionDenied]
      [(= n 19) ReadOnly]
      [(= n 32) SharingViolation]
      [(= n 17) CrossVolume]
      [(= n 145) NotEmpty]
      [(= n 267) WrongKind]
      [(= n 123) InvalidComponent]
      [(= n 206) NameTooLong]
      [(or (= n 1) (= n 50) (= n 87)) Unsupported]
      [(= n 995) Cancelled]
      [else fallback])))

(unsafe
  (define (close-state! [state : (MutPtr HandleState)]) : Outcome
    (unsafe
      (let
        [handle : i64 (deref state).handle]
        (when (= handle -1) (return Closed))
        (set! (deref state).handle -1)
        (cfg rooted-windows-test (+= test-close-count 1))
        (let
          [result : Outcome
            (cfg
              windows
              (if (= (io.io-win-close-handle handle) (cast 0 : i32))
                (win32-outcome (io.io-win-get-last-error) CloseFailure)
                (cfg
                  rooted-windows-test
                  (if (match test-fault
                    [(FlushAndClose) true]
                    [_ false])
                    CloseFailure
                    Ok)
                  Ok))
              Unsupported)]
          (set!
            (deref state).status
            (Status (deref state).status.operation result))
          result)))))

(unsafe
  (define (drop-state [state : (MutPtr HandleState)]) : unit
    (unsafe
      (close-state! state))
    unit))

;: Return the recorded directory acquisition and close outcomes.
(define (directory-status [dir : (& Directory)]) : Status
  (unsafe
    (deref dir.state).status))

;: Return the recorded file operation and close outcomes.
(define (file-status [file : (& File)]) : Status
  (unsafe
    (deref file.state).status))

;: Close once and report the close outcome. A subsequent close returns Closed.
(define (close-directory! [dir : (&mut Directory)]) : Outcome
  (unsafe
    (close-state! dir.state)))

(cfg
  windows
  (unsafe
    (extern (open-wide
      [name : (Ptr u16)]
      [access : u32]
      [share : u32]
      [security : i64]
      [disposition : u32]
      [flags : u32]
      [template : i64]) : i64 (:symbol "CreateFileW"))))

;: Eight-byte FILE_ATTRIBUTE_TAG_INFO returned by GetFileInformationByHandleEx.
(defstruct AttributeTag
  (:repr c)
  (attributes u32)
  (tag u32))

(cfg
  windows
  (unsafe
    (extern (query-tag
      [handle : i64]
      [kind : i32]
      [buffer : (MutPtr u8)]
      [size : u32]) : i32 (:symbol "GetFileInformationByHandleEx"))))

(cfg
  windows
  (unsafe
    (extern (file-type [handle : i64]) : u32 (:symbol "GetFileType"))))

;: FILE_TRAVERSE and FILE_READ_ATTRIBUTES for the retained root.
(define root-access : u32
  (cast 0xa0 : u32))

;: Retained child directories additionally need SYNCHRONIZE for synchronous NT I/O.
(define directory-access : u32
  (bit-or root-access fs.fs-windows-synchronize))

;: DELETE for a source handle used by rename or disposition.
(define directory-mutation-access : u32
  (bit-or directory-access (cast 0x10000 : u32)))

;: FILE_LIST_DIRECTORY is needed only for a handle used to walk a tree.
(define directory-tree-access : u32
  (bit-or directory-mutation-access (cast 1 : u32)))

;: Let the producer and exact-object mutation open share the retained claim.
(define child-share : u32
  (cast 7 : u32))

(cfg
  windows
  (unsafe
    (define (verify-kind [handle : i64] [directory : bool] [cancel : (-> bool)]) : Outcome
      (when (cancel) (return Cancelled))
      (let
        [info : AttributeTag (AttributeTag (cast 0 : u32) (cast 0 : u32))]
        (cfg
          rooted-windows-test
          (when
            (match test-fault
              [(Query) true]
              [_ false])
            (return IoFailure)))
        (when
          (=
            (unsafe
              (query-tag
                handle
                (cast 9 : i32)
                (ptr-cast (ptr-addr-of info) : (MutPtr u8))
                (cast (comptime (size-of (type AttributeTag))) : u32)))
            (cast 0 : i32))
          (return (win32-outcome (io.io-win-get-last-error) IoFailure)))
        (cond
          [(cancel) Cancelled]
          [(!= (bit-and info.attributes (cast 0x400 : u32)) (cast 0 : u32))
            UnsafeResolution]
          [(!=
              directory
              (!= (bit-and info.attributes (cast 0x10 : u32)) (cast 0 : u32)))
            WrongKind]
          [(!=
              (unsafe
                (file-type handle))
              (cast 1 : u32))
            WrongKind]
          [else Ok])))))

;: Turn one acquired handle into state, disposing of it before returning any
;: post-open error. The operation and close outcome remain available together.
(unsafe
  (define (admit [handle : i64] [operation : Outcome]) : (MutPtr HandleState)
    (unsafe
      (let
        [state : (MutPtr HandleState) (new-state handle operation)]
        (match operation
          [(Ok) unit]
          [_
            (close-state! state)
            unit])
        state))))

;: Open and verify the caller-selected directory, rejecting a final reparse point.
(cfg
  windows
  (define (open-root [path : (& str)] [cancel : (-> bool)]) : Directory
    (unsafe
      (match (wide-name path false 32766)
        [(Rejected reason) (Directory (new-state -1 reason))]
        [(Encoded name)
          (if (cancel)
            (Directory (new-state -1 Cancelled))
            (let
              [handle : i64
                (open-wide
                  (ptr-cast (__tl_array-data name) : (Ptr u16))
                  root-access
                  (cast 7 : u32)
                  0
                  (cast 3 : u32)
                  (cast 0x02200000 : u32)
                  0)]
              (if (= handle -1)
                (Directory
                  (new-state
                    -1
                    (win32-outcome (io.io-win-get-last-error) IoFailure)))
                (Directory (admit handle (verify-kind handle true cancel))))))]))))

(cfg
  windows
  (unsafe
    (define (acquire-child
      [parent : (& Directory)]
      [text : (& str)]
      [budget : i64]
      [directory : bool]
      [create : bool]
      [access : u32]
      [cancel : (-> bool)]) : (MutPtr HandleState)
      (unsafe
        (let
          [handle : i64 (deref parent.state).handle]
          (when (= handle -1) (return (new-state -1 Closed)))
          (match (wide-name text true budget)
            [(Rejected reason) (new-state -1 reason)]
            [(Encoded name)
              (when (cancel) (return (new-state -1 Cancelled)))
              (let
                [result : fs.FsWindowsNtCreateResult
                  (fs.windows-nt-create-file-relative
                    handle
                    (__tl_array-data name)
                    (cast (* 2 (array-length name)) : u16)
                    access
                    child-share
                    (if create
                      fs.fs-windows-file-create
                      fs.fs-windows-file-open)
                    (bit-or
                      fs.fs-windows-file-synchronous-io-nonalert
                      (if directory
                        fs.fs-windows-file-directory-file
                        fs.fs-windows-file-non-directory-file)))]
                (match result
                  [(OkWindowsNtCreate child)
                    (let
                      [state : (MutPtr HandleState)
                        (admit
                          child
                          (if create
                            (if (cancel)
                              Cancelled
                              Ok)
                            (verify-kind child directory cancel)))]
                      (set! (deref state).owned-child create)
                      state)]
                  [_ (new-state -1 (relative-open-error result))]))]))))))

;: Open an existing physical directory relative to the retained parent with
;: FILE_OPEN. A reparse point at the name, such as a junction, is refused with
;: UnsafeResolution, and a non-directory with WrongKind.
(cfg
  windows
  (define (reopen-directory
    [parent : (& Directory)]
    [name : (& str)]
    [budget : i64]
    [cancel : (-> bool)]) : Directory
    (Directory
      (unsafe
        (acquire-child parent name budget true false directory-access cancel)))))

;: FILE_ID_INFO returned by GetFileInformationByHandleEx: the volume serial
;: number and the 128-bit file ID that name one object on that volume.
(defstruct FileId
  (:repr c)
  (volume u64)
  (low u64)
  (high u64))

;: Ok when both handles name one object, UnsafeResolution otherwise.
(cfg
  windows
  (unsafe
    (define (same-object [held : i64] [other : i64]) : Outcome
      (let
        [first : FileId (FileId (cast 0 : u64) (cast 0 : u64) (cast 0 : u64))]
        [second : FileId (FileId (cast 0 : u64) (cast 0 : u64) (cast 0 : u64))]
        [size : u32 (cast (comptime (size-of (type FileId))) : u32)]
        (when
          (or
            (=
              (unsafe
                (query-tag
                  held
                  (cast 18 : i32)
                  (ptr-cast (ptr-addr-of first) : (MutPtr u8))
                  size))
              (cast 0 : i32))
            (=
              (unsafe
                (query-tag
                  other
                  (cast 18 : i32)
                  (ptr-cast (ptr-addr-of second) : (MutPtr u8))
                  size))
              (cast 0 : i32)))
          (return (win32-outcome (io.io-win-get-last-error) IoFailure)))
        (if (and
          (= first.volume second.volume)
          (= first.low second.low)
          (= first.high second.high))
          Ok
          UnsafeResolution)))))

;: Report whether `name` under the retained parent still names the retained
;: directory: Ok when it does, UnsafeResolution when it names another object or
;: a reparse point. The observation handle's close outcome is kept alongside.
(cfg
  windows
  (define (directory-at
    [parent : (& Directory)]
    [name : (& str)]
    [budget : i64]
    [dir : (& Directory)]
    [cancel : (-> bool)]) : Status
    (with
      ([observed (reopen-directory parent name budget cancel) drop-directory])
      (let
        [opened : Status (directory-status (& observed))]
        [held : i64
          (unsafe
            (deref dir.state).handle)]
        (cond
          [(not (ok-outcome? opened.operation)) opened]
          [(= held -1) (Status Closed (close-directory! (&mut observed)))]
          [else
            (let
              [same : Outcome
                (unsafe
                  (same-object
                    held
                    (unsafe
                      (deref observed.state).handle)))]
              (Status same (close-directory! (&mut observed))))])))))

;: Map a failed relative NT open to a rooted filesystem outcome.
(define (relative-open-error [error : fs.FsWindowsNtCreateResult]) : Outcome
  (match error
    [(WindowsNtCreateAlreadyExists) AlreadyExists]
    [(WindowsNtCreateReparsePoint) UnsafeResolution]
    [(WindowsNtCreateNotFound) NotFound]
    [(WindowsNtCreateSharingViolation) SharingViolation]
    [(WindowsNtCreateAccessDenied) PermissionDenied]
    [(WindowsNtCreateWrongKind) WrongKind]
    [(WindowsNtCreateInvalidName) InvalidComponent]
    [(WindowsNtCreateNameTooLong) NameTooLong]
    [(WindowsNtCreateUnsupported) Unsupported]
    [(WindowsNtCreateCancelled) Cancelled]
    [_ IoFailure]))

;: Create one directory and retain its live handle for descendant operations.
(cfg
  windows
  (define (create-directory
    [parent : (& Directory)]
    [name : (& str)]
    [budget : i64]
    [cancel : (-> bool)]) : Directory
    (Directory
      (unsafe
        (acquire-child
          parent
          name
          budget
          true
          true
          directory-mutation-access
          cancel)))))

;: Exclusively claim a directory that an external producer may use as its cwd.
;: Windows cwd opens share read and write. Acquire DELETE after the producer exits.
(cfg
  windows
  (define (create-population-directory
    [parent : (& Directory)]
    [name : (& str)]
    [budget : i64]
    [cancel : (-> bool)]) : Directory
    (Directory
      (unsafe
        (acquire-child parent name budget true true directory-access cancel)))))

;: Create one ordinary file exclusively relative to the borrowed directory.
(cfg
  windows
  (define (create-file
    [parent : (& Directory)]
    [name : (& str)]
    [budget : i64]
    [cancel : (-> bool)]) : File
    (File
      (unsafe
        (acquire-child
          parent
          name
          budget
          false
          true
          (bit-or fs.fs-windows-synchronize (cast 0x10082 : u32))
          cancel)))))

(cfg
  windows
  (unsafe
    (define (write-chunk
      [handle : i64]
      [data : (Ptr u8)]
      [request : i32]
      [written : (MutPtr i32)]) : i32
      (let
        [count : i32 request]
        (cfg
          rooted-windows-test
          (match test-fault
            [(ZeroWrite) (return (cast 1 : i32))]
            [(ShortWrite)
              (when (> request (cast 2 : i32)) (set! count (cast 2 : i32)))]
            [_ unit]))
        (unsafe
          (io.io-win-write-file handle data count written 0))))))

(cfg
  windows
  (unsafe
    (define (flush-handle [handle : i64]) : Outcome
      (cfg
        rooted-windows-test
        (when
          (match test-fault
            [(FlushAndClose) true]
            [_ false])
          (return FlushFailure)))
      (if (=
        (unsafe
          (io.io-win-flush-file-buffers handle))
        0)
        (win32-outcome (io.io-win-get-last-error) FlushFailure)
        Ok))))

(cfg
  windows
  (unsafe
    (define (write-contents
      [handle : i64]
      [data : (& bytes)]
      [promised : i64]
      [flush : bool]
      [cancel : (-> bool)]) : Outcome
      (when (!= promised (byte_buf.bytes-length data)) (return LengthMismatch))
      (let
        [offset : i64 0]
        (while (< offset promised)
          (when (cancel) (return Cancelled))
          (let
            [left : i64 (- promised offset)]
            [request : i32
              (cast
                (if (< left 0x7fffffff)
                  left
                  0x7fffffff)
                : i32)]
            [written : i32 (cast 0 : i32)]
            (when
              (=
                (unsafe
                  (write-chunk
                    handle
                    (ptr-offset (byte_buf.bytes-data data) offset)
                    request
                    (ptr-addr-of written)))
                (cast 0 : i32))
              (return (win32-outcome (io.io-win-get-last-error) WriteFailure)))
            (when
              (or (<= written (cast 0 : i32)) (> written request))
              (return WriteFailure))
            (+= offset (cast written : i64))))
        (when (cancel) (return Cancelled))
        (if flush
          (unsafe
            (flush-handle handle))
          Ok)))))

(cfg
  windows
  (define (write-file!
    [file : (&mut File)]
    [data : (& bytes)]
    [promised : i64]
    [flush : bool]
    [cancel : (-> bool)]) : Outcome
    (unsafe
      (let
        [handle : i64 (deref file.state).handle]
        (when (= handle -1) (return Closed))
        (match (deref file.state).status.operation
          [(Ok) unit]
          [_ (return (deref file.state).status.operation)])
        (let
          [result : Outcome (write-contents handle data promised flush cancel)]
          (set! (deref file.state).status (Status result Closed))
          result)))))

;: Write the promised bytes, optionally flush, then report the operation and close independently.
(cfg
  windows
  (define (finish!
    [file : (&mut File)]
    [data : (& bytes)]
    [promised : i64]
    [executable : bool]
    [flush : bool]
    [cancel : (-> bool)]) : Finished
    (unsafe
      (let
        [handle : i64 (deref file.state).handle]
        (when
          (= handle -1)
          (return (Finished (Status Closed Closed) executable)))
        (let
          [operation : Outcome (write-file! file data promised flush cancel)]
          (close-state! file.state)
          (Finished (Status operation (file-status file).close) executable))))))

;: Acquire an independent read cursor relative to a retained directory.
(cfg
  windows
  (define (open-reader
    [parent : (& Directory)]
    [name : (& str)]
    [budget : i64]
    [cancel : (-> bool)]) : Reader
    (Reader
      (unsafe
        (acquire-child
          parent
          name
          budget
          false
          false
          (bit-or fs.fs-windows-synchronize (cast 0x81 : u32))
          cancel)))))

;: Return acquisition and close results for a retained reader.
(define (reader-status [reader : (& Reader)]) : Status
  (unsafe
    (deref reader.state).status))

;: Close the independent read cursor once.
(define (close-reader! [reader : (&mut Reader)]) : Outcome
  (unsafe
    (close-state! reader.state)))

;: Close the staging writer without changing its directory entry.
(define (close-file! [file : (&mut File)]) : Outcome
  (unsafe
    (close-state! file.state)))

;: ReadFile progress and terminal outcomes for a caller-owned buffer.
(defenum ReadResult
  (Progress i64)
  (EndOfFile)
  (ZeroRequest)
  (ReadError Outcome))

;: Reuse the initialized prefix of storage. Positive short reads are progress.
(cfg
  windows
  (define (read-into!
    [reader : (&mut Reader)]
    [storage : (&mut bytes)]
    [count : i64]
    [cancel : (-> bool)]) : ReadResult
    (unsafe
      (let
        [handle : i64 (deref reader.state).handle]
        [received : i32 (cast 0 : i32)]
        (cond
          [(= handle -1) (ReadError Closed)]
          [(or
              (< count 0)
              (> count (byte_buf.bytes-mut-length storage))
              (> count 0x7fffffff))
            (ReadError LengthMismatch)]
          [(cancel) (ReadError Cancelled)]
          [(= count 0) ZeroRequest]
          [(cfg
              rooted-windows-test
              (match test-fault
                [(ReadFailure) true]
                [_ false])
              false)
            (ReadError IoFailure)]
          [(=
              (io.io-win-read-file
                handle
                (byte_buf.bytes-mut-data storage)
                (cast count : i32)
                (ptr-addr-of received)
                0)
              0)
            (let
              [code : i32 (io.io-win-get-last-error)]
              (if (= code 38)
                EndOfFile
                (ReadError (win32-outcome code IoFailure))))]
          [(= received 0) EndOfFile]
          [(or (< received 0) (> (cast received : i64) count))
            (ReadError IoFailure)]
          [else (Progress (cast received : i64))])))))

(cfg
  windows
  (define (rewind! [reader : (&mut Reader)] [cancel : (-> bool)]) : Outcome
    (unsafe
      (let
        [handle : i64 (deref reader.state).handle]
        [position : i64 -1]
        (cond
          [(= handle -1) Closed]
          [(cancel) Cancelled]
          [(=
              (io.io-win-set-file-pointer-ex
                handle
                0
                (ptr-addr-of position)
                (cast 0 : i32))
              0)
            (win32-outcome (io.io-win-get-last-error) IoFailure)]
          [(!= position 0) IoFailure]
          [else Ok])))))

;: Select collision or replacement at the destination entry.
(defenum RenamePolicy
  (NoReplace)
  (ReplaceExisting))

;: Independent publication and pre-rename data flush results.
(defstruct Publication
  (operation Outcome)
  (flush Outcome))

;: Select atomic visibility, a source file flush, or required namespace durability.
(defenum Durability
  (Visible)
  (FileData)
  (Namespace))

;: Probe only the length of a volume-GUID path. Network shares lack a local
;: mount-manager GUID. No path is retrieved or used for an operation.
(cfg
  windows
  (unsafe
    (extern (guid-path-length
      [handle : i64]
      [buffer : i64]
      [capacity : u32]
      [flags : u32]) : u32 (:symbol "GetFinalPathNameByHandleW"))))

(cfg
  windows
  (unsafe
    (extern (volume-info
      [handle : i64]
      [label : i64]
      [capacity : u32]
      [serial : i64]
      [max-component : i64]
      [flags : i64]
      [name : (MutPtr u16)]
      [units : u32]) : i32 (:symbol "GetVolumeInformationByHandleW"))))

(cfg
  windows
  (unsafe
    (define (local-publication-volume? [handle : i64]) : bool
      (unsafe
        (let
          [name : (Array u16 16) (make-array u16 16)]
          (and
            (!= (guid-path-length handle 0 (cast 0 : u32) (cast 9 : u32)) 0)
            (!=
              (volume-info
                handle
                0
                (cast 0 : u32)
                0
                0
                0
                (ptr-addr-of (array-ref name 0))
                (cast 16 : u32))
              0)
            (= (array-ref name 4) 0)
            (or
              (and
                (= (array-ref name 0) 78)
                (= (array-ref name 1) 84)
                (= (array-ref name 2) 70)
                (= (array-ref name 3) 83))
              (and
                (= (array-ref name 0) 82)
                (= (array-ref name 1) 101)
                (= (array-ref name 2) 70)
                (= (array-ref name 3) 83)))))))))

;; The private rooted rename boundary accepts only FileRenameInformationEx (65).
(cfg
  windows
  (unsafe
    (extern (nt-rename-information
      [handle : i64]
      [iosb : (MutPtr fs.FsWindowsIoStatusBlock)]
      [info : (Ptr fs.FsWindowsRenameInfo)]
      [size : u32]
      [class : i32]) : i32 (:symbol "NtSetInformationFile"))))

;: Classify the synchronous rename result directly, before exposing it to callers.
(define (rename-outcome [status : i32]) : Outcome
  (cond
    [(= status (cast 0 : i32)) Ok]
    [(= status (cast 0xc0000035 : i32)) AlreadyExists]
    [(= status (cast 0xc0000043 : i32)) SharingViolation]
    [(= status (cast 0xc0000022 : i32)) PermissionDenied]
    [(= status (cast 0xc00000a2 : i32)) ReadOnly]
    [(= status (cast 0xc00000d4 : i32)) CrossVolume]
    [(= status (cast 0xc0000101 : i32)) NotEmpty]
    [(or (= status (cast 0xc0000034 : i32)) (= status (cast 0xc000003a : i32)))
      NotFound]
    [(or (= status (cast 0xc00000ba : i32)) (= status (cast 0xc0000103 : i32)))
      WrongKind]
    [(= status (cast 0xc0000033 : i32)) InvalidComponent]
    [(= status (cast 0xc0000106 : i32)) NameTooLong]
    [(= status (cast 0xc0000120 : i32)) Cancelled]
    [(or
        (= status (cast 0xc0000002 : i32))
        (= status (cast 0xc0000003 : i32))
        (= status (cast 0xc000000d : i32))
        (= status (cast 0xc0000010 : i32))
        (= status (cast 0xc00000bb : i32)))
      Unsupported]
    [else IoFailure]))

(cfg
  windows
  (unsafe
    (define (rename-child!
      [state : (MutPtr HandleState)]
      [directory : bool]
      [parent : (& Directory)]
      [text : (& str)]
      [budget : i64]
      [policy : RenamePolicy]
      [durability : Durability]
      [cancel : (-> bool)]) : Publication
      (unsafe
        (let
          [flush : Outcome NotAttempted]
          [source : i64 (deref state).handle]
          [destination : i64 (deref parent.state).handle]
          (when
            (or (= source -1) (= destination -1))
            (return (Publication Closed flush)))
          (unless
            (deref state).owned-child
            (return (Publication Unsupported flush)))
          (match (deref state).status.operation
            [(Ok) unit]
            [_ (return (Publication (deref state).status.operation flush))])
          (match durability
            [(Namespace) (return (Publication Unsupported flush))]
            [(FileData)
              (when directory (return (Publication Unsupported flush)))]
            [_ unit])
          (match (wide-name text true budget)
            [(Rejected reason) (Publication reason flush)]
            [(Encoded units)
              (when (cancel) (return (Publication Cancelled flush)))
              (unless
                (and
                  (local-publication-volume? source)
                  (local-publication-volume? destination))
                (return (Publication Unsupported flush)))
              (match durability
                [(FileData)
                  (set! flush (flush-handle source))
                  (match flush
                    [(Ok) unit]
                    [_ (return (Publication NotAttempted flush))])]
                [_ unit])
              (let
                [offset : i64
                  (comptime
                    (offset-of (type fs.FsWindowsRenameInfo) first-unit))]
                [length : i64 (* 2 (array-length units))]
                [size : i64
                  (+ (comptime (size-of (type fs.FsWindowsRenameInfo))) length)]
                ;; The codec caps length at 65,534 bytes. Round the flexible
                ;; record up to native alignment, including its minimum sizeof.
                [storage : (__tl_dyn-array u64)
                  (__tl_make-array u64 (/ (+ size 7) 8))]
                [info : (MutPtr fs.FsWindowsRenameInfo)
                  (ptr-cast
                    (__tl_array-data storage)
                    : (MutPtr fs.FsWindowsRenameInfo))]
                [name : (MutPtr u16)
                  (ptr-cast
                    (ptr-offset (ptr-cast info : (MutPtr u8)) offset)
                    : (MutPtr u16))]
                [iosb : fs.FsWindowsIoStatusBlock
                  (fs.FsWindowsIoStatusBlock 0 0)]
                [flags : u32
                  (cast
                    (match policy
                      [(ReplaceExisting) 3]
                      [(NoReplace) 0])
                    : u32)]
                [i : i64 0]
                (set! (deref info).flags flags)
                (set! (deref info).root-directory destination)
                (set! (deref info).name-bytes (cast length : u32))
                (while (< i (array-length units))
                  (ptr-write! (ptr-offset name i) (array-ref units i))
                  (+= i 1))
                (when (cancel) (return (Publication Cancelled flush)))
                (cfg
                  rooted-windows-test
                  (when
                    (match test-fault
                      [(RenameFailure) true]
                      [_ false])
                    (return (Publication IoFailure flush))))
                (Publication
                  (rename-outcome
                    (nt-rename-information
                      source
                      (ptr-addr-of iosb)
                      (ptr-cast info : (Ptr fs.FsWindowsRenameInfo))
                      (cast size : u32)
                      (cast 65 : i32)))
                  flush))]))))))

(cfg
  windows
  (define (rename-file!
    [file : (&mut File)]
    [parent : (& Directory)]
    [name : (& str)]
    [budget : i64]
    [policy : RenamePolicy]
    [durability : Durability]
    [cancel : (-> bool)]) : Publication
    (unsafe
      (rename-child!
        file.state
        false
        parent
        name
        budget
        policy
        durability
        cancel))))

(cfg
  windows
  (define (rename-directory!
    [dir : (&mut Directory)]
    [parent : (& Directory)]
    [name : (& str)]
    [budget : i64]
    [policy : RenamePolicy]
    [durability : Durability]
    [cancel : (-> bool)]) : Publication
    (unsafe
      (rename-child! dir.state true parent name budget policy durability cancel))))

;: Consume only the original exclusive-create authority. Deletion may remain
;: pending behind a reader even after our close succeeds.
(cfg
  windows
  (unsafe
    (define (dispose-child! [state : (MutPtr HandleState)] [cancel : (-> bool)]) : Status
      (unsafe
        (let
          [handle : i64 (deref state).handle]
          [mark : u8 (cast 1 : u8)]
          (when (= handle -1) (return (Status Closed Closed)))
          (unless
            (deref state).owned-child
            (return (Status Unsupported Closed)))
          (let
            [result : Outcome
              (cond
                [(cancel) Cancelled]
                [(cfg
                    rooted-windows-test
                    (match test-fault
                      [(DispositionFailure) true]
                      [_ false])
                    false)
                  IoFailure]
                [(=
                    (fs.fs-win-set-file-information
                      handle
                      (cast 4 : i32)
                      (ptr-cast (ptr-addr-of mark) : (Ptr u8))
                      (cast 1 : u32))
                    0)
                  (win32-outcome (io.io-win-get-last-error) IoFailure)]
                [else DispositionMarked])]
            (set! (deref state).status (Status result Closed))
            (close-state! state)
            (deref state).status))))))

(cfg
  windows
  (define (remove-file! [file : (&mut File)] [cancel : (-> bool)]) : Status
    (unsafe
      (dispose-child! file.state cancel))))

(cfg
  windows
  (define (remove-directory! [dir : (&mut Directory)] [cancel : (-> bool)]) : Status
    (unsafe
      (dispose-child! dir.state cancel))))

;: Acquire mutation rights on the retained exclusive claim. An empty NT name
;: reopens the object identified by the root handle without resolving a path.
(cfg
  windows
  (unsafe
    (define (open-owned-mutation [dir : (& Directory)] [access : u32]) : Directory
      (unsafe
        (let
          [handle : i64 (deref dir.state).handle]
          (when (= handle -1) (return (Directory (new-state -1 Closed))))
          (unless
            (deref dir.state).owned-child
            (return (Directory (new-state -1 Unsupported))))
          (let
            [result : fs.FsWindowsNtCreateResult
              (fs.windows-nt-create-file-relative
                handle
                (int->ptr (cast 0 : u64) : (MutPtr u16))
                (cast 0 : u16)
                access
                child-share
                fs.fs-windows-file-open
                (bit-or
                  fs.fs-windows-file-synchronous-io-nonalert
                  fs.fs-windows-file-directory-file))]
            (match result
              [(OkWindowsNtCreate child)
                (let
                  [state : (MutPtr HandleState) (new-state child Ok)]
                  (set! (deref state).owned-child true)
                  (Directory state))]
              [_ (Directory (new-state -1 (relative-open-error result)))])))))))

;: Publish the retained exclusive claim after the external producer exits.
(cfg
  windows
  (define (publish-owned-directory!
    [dir : (& Directory)]
    [destination : (& Directory)]
    [target : (& str)]
    [cancel : (-> bool)]) : (Tuple Publication Outcome)
    (when (cancel) (return (tuple (Publication Cancelled NotAttempted) Closed)))
    (with
      ([entry
          (unsafe
            (open-owned-mutation dir directory-mutation-access))
          drop-directory])
      (let
        [status : Status (directory-status (& entry))]
        (unless
          (ok-outcome? status.operation)
          (return
            (tuple (Publication status.operation NotAttempted) status.close)))
        (let
          [published : Publication
            (rename-directory!
              (&mut entry)
              destination
              target
              255
              NoReplace
              Visible
              cancel)]
          (tuple published (close-directory! (&mut entry))))))))

;: Open one existing entry for an explicit name mutation. Holding DELETE
;: without sharing it pins the name while this handle is being used. The
;: relative opener opens the final reparse entry itself.
(cfg
  windows
  (unsafe
    (define (open-mutation-entry
      [parent : (& Directory)]
      [name : (MutPtr u16)]
      [length : u16]
      [access : u32]) : Directory
      (unsafe
        (let
          [handle : i64 (deref parent.state).handle]
          (when (= handle -1) (return (Directory (new-state -1 Closed))))
          (let
            [result : fs.FsWindowsNtCreateResult
              (fs.windows-nt-create-file-relative
                handle
                name
                length
                access
                (cast 3 : u32)
                fs.fs-windows-file-open
                fs.fs-windows-file-synchronous-io-nonalert)]
            (match result
              [(OkWindowsNtCreate child)
                (let
                  [state : (MutPtr HandleState) (new-state child Ok)]
                  (set! (deref state).owned-child true)
                  (Directory state))]
              [_ (Directory (new-state -1 (relative-open-error result)))])))))))

;: Quarantine the entry at this name via an exact handle. The caller must
;: serialize admission and quarantine within its cache namespace.
(cfg
  windows
  (define (rename-entry-no-replace
    [parent : (& Directory)]
    [name : (& str)]
    [destination : (& Directory)]
    [target : (& str)]) : (Tuple Publication Outcome)
    (match (wide-name name true 255)
      [(Rejected reason) (tuple (Publication reason NotAttempted) Closed)]
      [(Encoded units)
        (with
          ([entry
              (unsafe
                (open-mutation-entry
                  parent
                  (__tl_array-data units)
                  (cast (* 2 (array-length units)) : u16)
                  directory-mutation-access))
              drop-directory])
          (let
            [status : Status (directory-status (& entry))]
            (unless
              (ok-outcome? status.operation)
              (return
                (tuple (Publication status.operation NotAttempted) status.close)))
            (let
              [renamed : Publication
                (rename-directory!
                  (&mut entry)
                  destination
                  target
                  255
                  NoReplace
                  Visible
                  never-cancel)]
              (tuple renamed (close-directory! (&mut entry))))))])))

(cfg
  windows
  (unsafe
    (define (remove-open-entry! [entry : (&mut Directory)]) : Status
      (unsafe
        (let
          [state : (MutPtr HandleState) entry.state]
          [flags : u32 (cast 0x13 : u32)]
          [operation : Outcome
            (if (=
              (fs.fs-win-set-file-information
                (deref state).handle
                (cast 21 : i32)
                (ptr-cast (ptr-addr-of flags) : (Ptr u8))
                (cast 4 : u32))
              0)
              (win32-outcome (io.io-win-get-last-error) IoFailure)
              Ok)]
          (Status operation (close-directory! entry)))))))

(cfg
  windows
  (unsafe
    (define (remove-tree-entry!
      [parent : (& Directory)]
      [name : (MutPtr u16)]
      [length : u16]
      [depth : i64]
      [budget : (&mut i64)]
      [top : bool]) : Status
      (with
        ([entry
            (unsafe
              (open-mutation-entry parent name length directory-tree-access))
            drop-directory])
        (let
          [opened : Status (directory-status (& entry))]
          (unless (ok-outcome? opened.operation) (return opened))
          (unsafe
            (let
              [handle : i64 (deref entry.state).handle]
              [info : AttributeTag (AttributeTag (cast 0 : u32) (cast 0 : u32))]
              (when
                (=
                  (query-tag
                    handle
                    (cast 9 : i32)
                    (ptr-cast (ptr-addr-of info) : (MutPtr u8))
                    (cast 8 : u32))
                  0)
                (let
                  [result : Outcome
                    (win32-outcome (io.io-win-get-last-error) IoFailure)]
                  (return (Status result (close-directory! (&mut entry))))))
              ;; The top of a removal must be a plain directory.
              (when
                (and
                  top
                  (!=
                    (bit-and info.attributes (cast 0x410 : u32))
                    (cast 0x10 : u32)))
                (return
                  (Status
                    (if (=
                      (bit-and info.attributes (cast 0x400 : u32))
                      (cast 0 : u32))
                      WrongKind
                      UnsafeResolution)
                    (close-directory! (&mut entry)))))
              ;; Below it, a reparse point, including a volume mount, is a leaf.
              (when
                (=
                  (bit-and info.attributes (cast 0x410 : u32))
                  (cast 0x10 : u32))
                (let
                  [cleared : Status
                    (clear-owned-directory (& entry) depth budget)]
                  (unless
                    (status-success? cleared)
                    (let
                      [closed : Outcome (close-directory! (&mut entry))]
                      (return
                        (if (ok-outcome? closed)
                          cleared
                          (Status cleared.operation closed)))))))
              (remove-open-entry! (&mut entry)))))))))

;: Remove the physical directory tree named `name` through one exclusive
;: handle. A reparse point or file at `name` is rejected; below it, reparse
;: points are leaves and are never followed.
(cfg
  windows
  (define (remove-entry-tree!
    [parent : (& Directory)]
    [name : (& str)]
    [depth : i64]) : Status
    (match (wide-name name true 255)
      [(Rejected reason) (Status reason Closed)]
      [(Encoded units)
        (let
          [budget : i64 262144]
          (unsafe
            (remove-tree-entry!
              parent
              (__tl_array-data units)
              (cast (* 2 (array-length units)) : u16)
              depth
              (&mut budget)
              true)))])))

(cfg
  windows
  (unsafe
    (define (clear-owned-directory
      [dir : (& Directory)]
      [depth : i64]
      [budget : (&mut i64)]) : Status
      (when (<= depth 0) (return (Status LengthMismatch Closed)))
      (unsafe
        (let
          [handle : i64 (deref dir.state).handle]
          [storage : (__tl_dyn-array u64) (__tl_make-array u64 4096)]
          [base : (MutPtr u8)
            (ptr-cast (__tl_array-data storage) : (MutPtr u8))]
          [class : i32 (cast 15 : i32)]
          (when (= handle -1) (return (Status Closed Closed)))
          (while true
            (when
              (= (query-tag handle class base (cast 32768 : u32)) 0)
              (let
                [error : i32 (io.io-win-get-last-error)]
                (return
                  (Status
                    (if (= error 18)
                      Ok
                      (win32-outcome error IoFailure))
                    Closed))))
            (let
              [offset : i64 0]
              [removed-any : bool false]
              (while true
                ;; FILE_FULL_DIR_INFO has a 68-byte fixed header.
                (when
                  (> offset (- 32768 68))
                  (return (Status IoFailure Closed)))
                (let
                  [record : (MutPtr u8) (ptr-offset base offset)]
                  [next : i64
                    (cast (ptr-read (ptr-cast record : (Ptr u32))) : i64)]
                  [length : i64
                    (cast
                      (ptr-read (ptr-cast (ptr-offset record 60) : (Ptr u32)))
                      : i64)]
                  [extent : i64
                    (if (= next 0)
                      (- 32768 offset)
                      next)]
                  (when
                    (or
                      (> (+ offset extent) 32768)
                      (< length 2)
                      (> length 510)
                      (!= (% length 2) 0)
                      (> (+ 68 length) extent)
                      (!= (% next 8) 0))
                    (return (Status IoFailure Closed)))
                  (let
                    [name : (MutPtr u16)
                      (ptr-cast (ptr-offset record 68) : (MutPtr u16))]
                    (unless
                      (and
                        (<= length 4)
                        (= (ptr-read name) (cast 46 : u16))
                        (or
                          (= length 2)
                          (= (ptr-read (ptr-offset name 1)) (cast 46 : u16))))
                      (when
                        (<= (deref budget) 0)
                        (return (Status LengthMismatch Closed)))
                      (set! (deref budget) (- (deref budget) 1))
                      (let
                        [removed : Status
                          (with-scratch
                            (remove-tree-entry!
                              dir
                              name
                              (cast length : u16)
                              (- depth 1)
                              budget
                              false))]
                        (unless (status-success? removed) (return removed))
                        (set! removed-any true))))
                  (when (= next 0) (break))
                  (+= offset next)))
              ;; After deleting a page, restart enumeration so directory
              ;; cursor changes cannot skip an entry.
              (set!
                class
                (if removed-any
                  (cast 15 : i32)
                  (cast 14 : i32)))))
          (Status IoFailure Closed))))))

;: Supply a cancellation callback for operations that must run to completion.
(define (never-cancel) : bool
  false)

;: Report whether the operation returned Ok.
(define (ok-outcome? [value : Outcome]) : bool
  (match value
    [(Ok) true]
    [_ false]))

;: Accept a successful operation with a successful close or an already closed handle.
(define (status-success? [status : Status]) : bool
  (and
    (ok-outcome? status.operation)
    (match status.close
      [(Closed) true]
      [_ (ok-outcome? status.close)])))

;: Delete a bounded tree through the stage handle and relative child handles.
(cfg
  windows
  (define (remove-owned-tree! [dir : (& Directory)] [depth : i64]) : Status
    (with
      ([entry
          (unsafe
            (open-owned-mutation dir directory-tree-access))
          drop-directory])
      (let
        [opened : Status (directory-status (& entry))]
        (unless (ok-outcome? opened.operation) (return opened))
        (let
          [budget : i64 262144]
          [cleared : Status
            (unsafe
              (clear-owned-directory (& entry) depth (&mut budget)))]
          (if (status-success? cleared)
            (unsafe
              (remove-open-entry! (&mut entry)))
            (let
              [closed : Outcome (close-directory! (&mut entry))]
              (if (ok-outcome? closed)
                cleared
                (Status cleared.operation closed)))))))))

(cfg test (import stdlib.test))

(test
  wide-name-contract
  (match (wide-name "é😀" true 3)
    [(Encoded units)
      (test.assert-i64-eq (array-length units) 3 "counted length")
      (test.assert-i64-eq (cast (array-ref units 0) : i64) 0xe9 "BMP")
      (test.assert-i64-eq
        (cast (array-ref units 1) : i64)
        0xd83d
        "high surrogate")
      (test.assert-i64-eq
        (cast (array-ref units 2) : i64)
        0xde00
        "low surrogate")]
    [_ (test.assert-true false "component accepted at exact budget")])
  (match (wide-name "C:/." false 4)
    [(Encoded units)
      (test.assert-i64-eq (array-length units) 5 "root includes terminator")
      (test.assert-i64-eq (cast (array-ref units 4) : i64) 0 "root terminator")]
    [_ (test.assert-true false "root permits colon, separator and dot")])
  (test.assert-true
    (match (wide-name "😀" true 1)
      [(Rejected (NameTooLong)) true]
      [_ false])
    "supplementary scalar exceeds one unit")
  (let
    [buf : byte_buf.ByteBuf (byte_buf.with-capacity 4)]
    (set! buf (byte_buf.push buf (cast 65 : u8)))
    (set! buf (byte_buf.push buf (cast 0xed : u8)))
    (set! buf (byte_buf.push buf (cast 0xa0 : u8)))
    (set! buf (byte_buf.push buf (cast 0x80 : u8)))
    (match (wide-name (& (byte_buf.to-string buf)) true 4)
      [(Rejected (InvalidUtf8 offset))
        (test.assert-i64-eq offset 2 "exact surrogate failure offset")]
      [_ (test.assert-true false "isolated surrogate rejected")])))

(test
  windows-name-length-bound
  (let
    [bytes : (__tl_dyn-array u8) (__tl_make-array u8 32768)]
    [i : i64 0]
    (while (< i 32768)
      (set! (array-ref bytes i) (cast 65 : u8))
      (+= i 1))
    (let
      [text : String (byte_buf.to-string (byte_buf.from-array bytes))]
      (test.assert-true
        (match (wide-name (& text) true 9223372036854775807)
          [(Rejected (NameTooLong)) true]
          [_ false])
        "65536 UTF-16 bytes refused")
      (match (wide-name (& (string.substring (& text) 0 32767)) true 32767)
        [(Encoded name)
          (test.assert-i64-eq
            (array-length name)
            32767
            "65534 UTF-16 bytes accepted")]
        [_ (test.assert-true false "maximal counted name")]))))

(test
  windows-directory-abi
  (test.assert-i64-eq
    (comptime (size-of (type AttributeTag)))
    8
    "attribute tag info")
  (test.assert-i64-eq
    (cast root-access : i64)
    0xa0
    "traverse and read attributes")
  (test.assert-i64-eq
    (cast directory-access : i64)
    0x1000a0
    "synchronous directory with traverse")
  (test.assert-i64-eq
    (cast directory-mutation-access : i64)
    0x1100a0
    "directory mutation adds DELETE")
  (test.assert-i64-eq
    (cast directory-tree-access : i64)
    0x1100a1
    "tree walk adds FILE_LIST_DIRECTORY")
  (test.assert-i64-eq
    (cast child-share : i64)
    7
    "child claim shares read, write and delete"))

(test
  windows-native-create-status
  (test.assert-i64-eq
    (fs.windows-nt-create-handle-or
      (fs.fs-windows-nt-create-result-from-status (cast 0x108 : i32) 42)
      -1)
    42
    "OPLOCK_BREAK_IN_PROGRESS retains the completed handle")
  (test.assert-true
    (fs.windows-nt-create-failed?
      (fs.fs-windows-nt-create-result-from-status (cast 0x108 : i32) 0))
    "OPLOCK_BREAK_IN_PROGRESS requires a valid handle")
  (test.assert-true
    (match (fs.fs-windows-nt-create-result-from-status
      (cast 0xc00000ba : i32)
      -1)
      [(WindowsNtCreateWrongKind) true]
      [_ false])
    "FILE_IS_A_DIRECTORY")
  (test.assert-true
    (match (fs.fs-windows-nt-create-result-from-status
      (cast 0xc0000103 : i32)
      -1)
      [(WindowsNtCreateWrongKind) true]
      [_ false])
    "NOT_A_DIRECTORY")
  (test.assert-true
    (match (fs.fs-windows-nt-create-result-from-status
      (cast 0xc0000106 : i32)
      -1)
      [(WindowsNtCreateNameTooLong) true]
      [_ false])
    "NAME_TOO_LONG")
  (test.assert-true
    (match (fs.fs-windows-nt-create-result-from-status
      (cast 0xc0000043 : i32)
      -1)
      [(WindowsNtCreateSharingViolation) true]
      [_ false])
    "SHARING_VIOLATION")
  (test.assert-true
    (match (fs.fs-windows-nt-create-result-from-status
      (cast 0xc000009a : i32)
      -1)
      [(WindowsNtCreateFailed) true]
      [_ false])
    "INSUFFICIENT_RESOURCES")
  (test.assert-true
    (match (fs.fs-windows-nt-create-result-from-status
      (cast 0xc0000120 : i32)
      -1)
      [(WindowsNtCreateCancelled) true]
      [_ false])
    "CANCELLED")
  (test.assert-true
    (match (fs.fs-windows-nt-create-result-from-status
      (cast 0xc00000bb : i32)
      -1)
      [(WindowsNtCreateUnsupported) true]
      [_ false])
    "NOT_SUPPORTED"))

(test
  windows-native-rename-status
  (test.assert-true
    (and
      (match (rename-outcome (cast 0xc0000043 : i32))
        [(SharingViolation) true]
        [_ false])
      (match (rename-outcome (cast 0xc0000022 : i32))
        [(PermissionDenied) true]
        [_ false])
      (match (rename-outcome (cast 0xc00000a2 : i32))
        [(ReadOnly) true]
        [_ false])
      (match (rename-outcome (cast 0xc00000d4 : i32))
        [(CrossVolume) true]
        [_ false])
      (match (rename-outcome (cast 0xc0000003 : i32))
        [(Unsupported) true]
        [_ false])
      (match (rename-outcome (cast 0x103 : i32))
        [(IoFailure) true]
        [_ false]))
    "sharing, denial, write protection, volume, class and pending are distinct"))