;# Windows exclusive staging creation. The selected prefix is caller-trusted.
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
  (Closed))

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
  (status Status))

;: Move-only handle to a verified root or newly created directory.
(defstruct Directory
  (:cleanup drop-directory)
  (state (MutPtr HandleState) (:opaque) (:cleanup drop-state)))

;: Move-only handle to an exclusively created regular file.
(defstruct File
  (:cleanup drop-file)
  (state (MutPtr HandleState) (:opaque) (:cleanup drop-state)))

(unsafe
  (define (new-state [handle : i64] [result : Outcome]) : (MutPtr HandleState)
    (let
      [memory : (__tl_dyn-array HandleState) (__tl_make-array HandleState 1)]
      (set! (array-ref memory 0) (HandleState handle (Status result Closed)))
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
      [(or (= n 5) (= n 19) (= n 32)) PermissionDenied]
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

;: Close an unfinished file once without writing it.
(define (close-file! [file : (&mut File)]) : Outcome
  (unsafe
    (close-state! file.state)))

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
      [tag : (MutPtr AttributeTag)]
      [size : u32]) : i32 (:symbol "GetFileInformationByHandleEx"))))

;: FILE_TRAVERSE and FILE_READ_ATTRIBUTES for the retained root.
(define root-access : u32
  (cast 0xa0 : u32))

;: Retained child directories additionally need SYNCHRONIZE for synchronous NT I/O.
(define directory-access : u32
  (bit-or root-access fs.fs-windows-synchronize))

(cfg
  windows
  (unsafe
    (define (verify-root [handle : i64] [cancel : (-> bool)]) : Outcome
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
                (ptr-addr-of info)
                (cast (comptime (size-of (type AttributeTag))) : u32)))
            (cast 0 : i32))
          (return (win32-outcome (io.io-win-get-last-error) IoFailure)))
        (cond
          [(cancel) Cancelled]
          [(!= (bit-and info.attributes (cast 0x400 : u32)) (cast 0 : u32))
            UnsafeResolution]
          [(= (bit-and info.attributes (cast 0x10 : u32)) (cast 0 : u32))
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
                (Directory (admit handle (verify-root handle cancel))))))]))))

(cfg
  windows
  (unsafe
    (define (create-child
      [parent : (& Directory)]
      [text : (& str)]
      [budget : i64]
      [directory : bool]
      [cancel : (-> bool)]) : (MutPtr HandleState)
      (unsafe
        (let
          [handle : i64 (deref parent.state).handle]
          (when (= handle -1) (return (new-state -1 Closed)))
          (match (wide-name text true budget)
            [(Rejected reason) (new-state -1 reason)]
            [(Encoded name)
              (when (cancel) (return (new-state -1 Cancelled)))
              (match (fs.windows-nt-create-file-relative
                handle
                (__tl_array-data name)
                (cast (* 2 (array-length name)) : u16)
                (if directory
                  directory-access
                  (bit-or fs.fs-windows-synchronize (cast 0x82 : u32)))
                (cast 7 : u32)
                fs.fs-windows-file-create
                (bit-or
                  fs.fs-windows-file-synchronous-io-nonalert
                  (if directory
                    fs.fs-windows-file-directory-file
                    fs.fs-windows-file-non-directory-file)))
                [(OkWindowsNtCreate child)
                  (admit
                    child
                    (if (cancel)
                      Cancelled
                      Ok))]
                [(WindowsNtCreateAlreadyExists) (new-state -1 AlreadyExists)]
                [(WindowsNtCreateReparsePoint) (new-state -1 UnsafeResolution)]
                [(WindowsNtCreateNotFound) (new-state -1 NotFound)]
                [(WindowsNtCreateAccessDenied) (new-state -1 PermissionDenied)]
                [(WindowsNtCreateWrongKind) (new-state -1 WrongKind)]
                [(WindowsNtCreateInvalidName) (new-state -1 InvalidComponent)]
                [(WindowsNtCreateNameTooLong) (new-state -1 NameTooLong)]
                [(WindowsNtCreateUnsupported) (new-state -1 Unsupported)]
                [(WindowsNtCreateCancelled) (new-state -1 Cancelled)]
                [(WindowsNtCreateFailed) (new-state -1 IoFailure)])]))))))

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
        (create-child parent name budget true cancel)))))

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
        (create-child parent name budget false cancel)))))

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
        (when
          flush
          (cfg
            rooted-windows-test
            (when
              (match test-fault
                [(FlushAndClose) true]
                [_ false])
              (return FlushFailure)))
          (when
            (=
              (unsafe
                (io.io-win-flush-file-buffers handle))
              (cast 0 : i32))
            (return (win32-outcome (io.io-win-get-last-error) FlushFailure))))
        Ok))))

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
          [operation : Outcome
            (write-contents handle data promised flush cancel)]
          (set! (deref file.state).status (Status operation Closed))
          (close-state! file.state)
          (Finished (file-status file) executable))))))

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
    "synchronous directory with traverse"))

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
      [(WindowsNtCreateAccessDenied) true]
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