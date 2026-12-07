;# stdlib/fs.tl - Minimal filesystem helpers for TypeLisp tools.
;#
;# Provides recoverable current-directory and temporary-directory APIs, path-join,
;# lexical path normalization, safe relative suffix checks, and cleanup helpers on
;# top of direct platform FFI bindings:
;#
;# `mkdir-status`, `remove-file-status`, `remove-dir-status`,
;# `rename-status`, `try-atomic-replace`, `file-lock-acquire`,
;# `file-lock-release`, `read-dir-status`, `read-dir`,
;# `file-kind-status`, `file-size-status`, `file-size`,
;# `process-id`, `current-dir-status`, `current-dir`, and the Windows-only
;# `windows-nt-create-file-relative` rooted-operation boundary.
;#
;# Usage: `(import stdlib.fs)`
;#
;# ```typelisp
;# (import stdlib.fs)
;# (define joined : String
;#   (let
;#     [left : String "target"]
;#     [right : String "tool-output.s"]
;#     (fs.path-join (& left) (& right))))
;# ```
(cfg test (import stdlib.byte_buf))
(cfg (not windows) (import stdlib.clone))
(import stdlib.byte_buf_core)
(import stdlib.comptime)
(import stdlib.env)
(import stdlib.io)
(import stdlib.str_cat)
(import stdlib.string)
(import stdlib.vector)
(import (vector.vector String) as svec)
(cfg test (import stdlib.test))

;: Generated string-vector wrapper returned by filesystem vector APIs.
(defstruct FsStringVector
  (items svec.Vec))

;: Create an empty filesystem string vector backed by a generated string vector.
(define (string-vector-new)
  (:export-symbol "_tl_fs_stdlib_fs_fs_string_vector_new") : FsStringVector
  (FsStringVector (svec.new)))

;: Append a string to a filesystem string vector in place.
(define (string-vector-push!
  [items : (&mut items FsStringVector)]
  [value : String])
  (:export-symbol "_tl_fs_stdlib_fs_fs_string_vector_push_bang") : unit
  (svec.push-ref! (&mut items.items) value))

;: Result type for directory-listing APIs.
(defenum ResultIoStringVector
  (OkIoStringVector FsStringVector)
  (ErrIoStringVector io.IoError))

;: Return the number of strings in a filesystem string vector.
(define (string-vector-len [items : (& items FsStringVector)])
  (:export-symbol "_tl_fs_stdlib_fs_fs_string_vector_len") : i64
  (svec.len (& items.items)))

;: Return the string at `index`, or `fallback` when out of bounds.
(define (string-vector-get
  [items : (& items FsStringVector)]
  [index : i64]
  [fallback : String])
  (:export-symbol "_tl_fs_stdlib_fs_fs_string_vector_get") : String
  (svec.get (& items.items) index fallback))

;: Return true when a filesystem string vector contains `needle`.
(define (string-vector-contains?
  [items : (& items FsStringVector)]
  [needle : String])
  (:export-symbol "_tl_fs_stdlib_fs_fs_string_vector_contains_question") : bool
  (svec.contains? (& items.items) needle))

;: Raw host-boundary contract: path pointers must be live NUL-terminated byte
;: strings; buffers must be live, initialized or writable as the host operation
;: requires, and large enough for every supplied count/target structure; field
;: offsets must match the selected target ABI; integer descriptors and handles
;: must name live resources valid for the requested operation. The declarations
;: carrying these obligations are unsafe. Public wrappers below remain safe by
;: owning their storage, validating extents, and checking host results before
;: interpreting output.
;: Linux `mkdir` via the `mkdir` syscall (number 83).
(unsafe
  ;; lint-allow: unused-variable -- Linux-only syscall parameter
  (define (linux-syscall-mkdir [path : (Ptr u8)] [mode : i64]) : i64
    (cfg
      windows
      -1
      (io.linux-syscall-status
        (unsafe
          (syscall 83 (io.linux-ptr-arg path) mode))))))

;: Linux `unlink` via the `unlink` syscall (number 87).
(unsafe
  ;; lint-allow: unused-variable -- Linux-only syscall parameter
  (define (linux-syscall-unlink [path : (Ptr u8)]) : i64
    (cfg
      windows
      -1
      (io.linux-syscall-status
        (unsafe
          (syscall 87 (io.linux-ptr-arg path)))))))

;: Linux `rmdir` via the `rmdir` syscall (number 84).
(unsafe
  ;; lint-allow: unused-variable -- Linux-only syscall parameter
  (define (linux-syscall-rmdir [path : (Ptr u8)]) : i64
    (cfg
      windows
      -1
      (io.linux-syscall-status
        (unsafe
          (syscall 84 (io.linux-ptr-arg path)))))))

;: Linux `rename` via the `rename` syscall (number 82).
(unsafe
  ;; lint-allow: unused-variable -- Linux-only syscall parameter
  (define (linux-syscall-rename [source : (Ptr u8)] [destination : (Ptr u8)]) : i64
    (cfg
      windows
      -1
      (io.linux-syscall-status
        (unsafe
          (syscall 82 (io.linux-ptr-arg source) (io.linux-ptr-arg destination)))))))

;: Linux advisory whole-file lock via the `flock` syscall (number 73).
(unsafe
  ;; lint-allow: unused-variable -- Linux-only syscall parameter
  (define (linux-syscall-flock [fd : i64] [operation : i64]) : i64
    (cfg
      windows
      -1
      (io.linux-syscall-status
        (unsafe
          (syscall 73 fd operation))))))

;: Linux `getpid` via the `getpid` syscall (number 39); never fails.
(define (linux-syscall-getpid) : i64
  (cfg
    windows
    -1
    (unsafe
      (syscall 39))))

;: Linux `getcwd` via the `getcwd` syscall (number 79).
;: Returns the buffer pointer on success or a null pointer on error, matching
;: the C `getcwd` contract the callers expect.
(unsafe
  ;; lint-allow: unused-variable -- Linux-only syscall parameter
  (define (linux-syscall-getcwd [buf : (MutPtr u8)] [size : i64]) : (Ptr u8)
    (cfg
      windows
      (unsafe
        (int->ptr (cast 0 : u64) : (Ptr u8)))
      (let
        [ptr : i64
          (unsafe
            (io.linux-ptr-arg (ptr-cast buf : (Ptr u8))))]
        [result : i64
          (io.linux-syscall-status
            (unsafe
              (syscall 79 ptr size)))]
        (if (< result 0)
          (unsafe
            (int->ptr (cast 0 : u64) : (Ptr u8)))
          (unsafe
            (int->ptr (cast ptr : u64) : (Ptr u8))))))))

;: Linux `openat` syscall (number 257), used for directory enumeration.
(unsafe
  (define (linux-syscall-openat
    ;; lint-allow: unused-variable -- Linux-only syscall parameter
    [dirfd : i64]
    ;; lint-allow: unused-variable -- Linux-only syscall parameter
    [path : (Ptr u8)]
    ;; lint-allow: unused-variable -- Linux-only syscall parameter
    [flags : i64]
    ;; lint-allow: unused-variable -- Linux-only syscall parameter
    [mode : i64]) : i64
    (cfg
      windows
      -1
      (io.linux-syscall-status
        (unsafe
          (syscall 257 dirfd (io.linux-ptr-arg path) flags mode))))))

;: Linux `getdents64` syscall (number 217), returning bytes read or -1.
(unsafe
  (define (linux-syscall-getdents64
    ;; lint-allow: unused-variable -- Linux-only syscall parameter
    [fd : i64]
    ;; lint-allow: unused-variable -- Linux-only syscall parameter
    [buf : (MutPtr u8)]
    ;; lint-allow: unused-variable -- Linux-only syscall parameter
    [count : i64]) : i64
    (cfg
      windows
      -1
      (io.linux-syscall-status
        (unsafe
          (syscall
            217
            fd
            (io.linux-ptr-arg
              (unsafe
                (ptr-cast buf : (Ptr u8))))
            count))))))

;: Windows kernel32 bindings backing the directory/file primitives, replacing
;: the former `_mkdir`/`_unlink`/`_rmdir` CRT-ABI shims.
(cfg
  windows
  (unsafe
    (extern (fs-win-create-directory [arg0 : (Ptr u16)] [arg1 : i64]) : i32 (:symbol "CreateDirectoryW"))))

(cfg
  windows
  (unsafe
    (extern (fs-win-remove-directory [arg0 : (Ptr u16)]) : i32 (:symbol "RemoveDirectoryW"))))

(cfg
  windows
  (unsafe
    (extern (fs-win-delete-file [arg0 : (Ptr u16)]) : i32 (:symbol "DeleteFileW"))))

(cfg windows (extern (fs-win-get-last-error) : i32 (:symbol "GetLastError")))

;: Windows kernel32 blocking `Sleep` binding for transient-failure retries.
(cfg
  windows
  (extern (fs-win-sleep [milliseconds : u32]) : unit (:symbol "Sleep")))

;: Attempts a Windows path operation makes before it reports a transient
;: failure.
(cfg
  windows
  (define fs-windows-transient-retry-attempts : i64
    5))

;: Return true for Win32 errors that antivirus, the indexer or a pending delete
;: can cause for a short time: access denied (5), sharing violation (32), lock
;: violation (33) and directory not empty (145).
(cfg
  windows
  (define (fs-windows-transient-error-code? [code : i64]) : bool
    (or (= code 5) (= code 32) (= code 33) (= code 145))))

;: Pause before retrying after failed attempt `attempt` (1-based): 10, 20, 30
;: then 40 milliseconds.
(cfg
  windows
  (define (fs-windows-transient-retry-pause [attempt : i64]) : unit
    (fs-win-sleep (cast (* attempt 10) : u32))))

(cfg
  windows
  (unsafe
    (extern (fs-win-get-file-attributes-ex
      [arg0 : (Ptr u16)]
      [arg1 : i32]
      [arg2 : (MutPtr u8)]) : i32 (:symbol "GetFileAttributesExW"))))

(cfg
  windows
  (unsafe
    (extern (fs-win-find-first-file [arg0 : (Ptr u16)] [arg1 : (MutPtr u8)]) : i64 (:symbol "FindFirstFileW"))))

(cfg
  windows
  (unsafe
    (extern (fs-win-find-next-file [arg0 : i64] [arg1 : (MutPtr u8)]) : i32 (:symbol "FindNextFileW"))))

(cfg
  windows
  (unsafe
    (extern (fs-win-find-close [arg0 : i64]) : i32 (:symbol "FindClose"))))

;: Windows `_mkdir` replacement via CreateDirectoryW; ERROR_FILE_EXISTS (80)
;: and ERROR_ALREADY_EXISTS (183) map to EEXIST (17) so building over an
;: existing directory keeps the prior behavior (see the freestanding
;: errno-mapping fix).
(cfg
  windows
  (unsafe
    (define (fs-windows-mkdir [path : (Ptr u8)]) : i32
      (if (let
        [wide : (__tl_dyn-array u16)
          (unsafe
            (io.windows-extended-path path))]
        (or
          (= (array-length wide) 0)
          (=
            (unsafe
              (fs-win-create-directory
                (unsafe
                  (ptr-cast (__tl_array-data wide) : (Ptr u16)))
                0))
            (cast 0 : i32))))
        (begin
          (let
            [code : i64 (cast (fs-win-get-last-error) : i64)]
            (io.set-error-code
              (fs-windows-nonzero-status (fs-windows-error-status code))))
          (cast -1 : i32))
        (cast 0 : i32)))))

;: Windows `_unlink` replacement via DeleteFileW, retrying transient failures.
(cfg
  windows
  (unsafe
    (define (fs-windows-unlink [path : (Ptr u8)]) : i32
      (let
        [wide : (__tl_dyn-array u16)
          (unsafe
            (io.windows-extended-path path))]
        [attempt : i64 1]
        [done : bool false]
        [result : i32 (cast -1 : i32)]
        (while (not done)
          (if (or
            (= (array-length wide) 0)
            (=
              (unsafe
                (fs-win-delete-file
                  (unsafe
                    (ptr-cast (__tl_array-data wide) : (Ptr u16)))))
              (cast 0 : i32)))
            (let
              [code : i64 (cast (fs-win-get-last-error) : i64)]
              (if (and
                (fs-windows-transient-error-code? code)
                (< attempt fs-windows-transient-retry-attempts))
                (begin
                  (fs-windows-transient-retry-pause attempt)
                  (set! attempt (+ attempt 1)))
                (begin
                  (io.set-error-code
                    (fs-windows-nonzero-status (fs-windows-error-status code)))
                  (set! done true))))
            (begin
              (set! result (cast 0 : i32))
              (set! done true))))
        result))))

;: Windows `_rmdir` replacement via RemoveDirectoryW.
(cfg
  windows
  (unsafe
    (define (fs-windows-rmdir [path : (Ptr u8)]) : i32
      (if (let
        [wide : (__tl_dyn-array u16)
          (unsafe
            (io.windows-extended-path path))]
        (or
          (= (array-length wide) 0)
          (=
            (unsafe
              (fs-win-remove-directory
                (unsafe
                  (ptr-cast (__tl_array-data wide) : (Ptr u16)))))
            (cast 0 : i32))))
        (begin
          (let
            [code : i64 (cast (fs-win-get-last-error) : i64)]
            (io.set-error-code
              (fs-windows-nonzero-status (fs-windows-error-status code))))
          (cast -1 : i32))
        (cast 0 : i32)))))

;: Windows `GetCurrentProcessId` binding for process ids.
(extern (fs-windows-get-current-process-id) : u32 (:symbol "GetCurrentProcessId"))

;: Windows `GetCurrentDirectoryA` binding for current-directory lookup.
(unsafe
  (extern (fs-windows-get-current-directory [arg0 : u32] [arg1 : (MutPtr u8)]) : u32 (:symbol "GetCurrentDirectoryA")))

;: Windows kernel32 binding for path moves, replacing the former `rename`
;: CRT-ABI shim.
(cfg
  windows
  (unsafe
    (extern (fs-win-move-file-ex
      [arg0 : (Ptr u16)]
      [arg1 : (Ptr u16)]
      [arg2 : i32]) : i32 (:symbol "MoveFileExW"))))

(cfg
  windows
  (extern (fs-win-are-file-apis-ansi) : i32 (:symbol "AreFileApisANSI")))

(cfg
  windows
  (unsafe
    (extern (fs-win-multi-byte-to-wide-char
      [codepage : u32]
      [flags : u32]
      [path : (Ptr u8)]
      [path-length : i32]
      [wide : (MutPtr u16)]
      [capacity : i32]) : i32 (:symbol "MultiByteToWideChar"))))

(cfg
  windows
  (unsafe
    (extern (fs-win-wide-char-to-multi-byte
      [codepage : u32]
      [flags : u32]
      [wide : (Ptr u16)]
      [wide-length : i32]
      [bytes : (MutPtr u8)]
      [capacity : i32]
      [default-char : i64]
      [used-default : i64]) : i32 (:symbol "WideCharToMultiByte"))))

(cfg
  windows
  (unsafe
    (extern (fs-win-set-file-information
      [handle : i64]
      [info-class : i32]
      [info : (Ptr u8)]
      [size : u32]) : i32 (:symbol "SetFileInformationByHandle"))))

;: Windows kernel32 bindings for a crash-released advisory byte-range lock.
(cfg
  windows
  (unsafe
    (extern (fs-win-create-file
      [arg0 : (Ptr u8)]
      [arg1 : i64]
      [arg2 : i64]
      [arg3 : i64]
      [arg4 : i64]
      [arg5 : i64]
      [arg6 : i64]) : i64 (:symbol "CreateFileA"))))

(cfg
  windows
  (unsafe
    (extern (fs-win-lock-file-ex
      [arg0 : i64]
      [arg1 : i32]
      [arg2 : i32]
      [arg3 : i32]
      [arg4 : i32]
      [arg5 : (MutPtr u8)]) : i32 (:symbol "LockFileEx"))))

(cfg
  windows
  (unsafe
    (extern (fs-win-unlock-file-ex
      [arg0 : i64]
      [arg1 : i32]
      [arg2 : i32]
      [arg3 : i32]
      [arg4 : (MutPtr u8)]) : i32 (:symbol "UnlockFileEx"))))

(cfg
  windows
  (unsafe
    (extern (fs-win-close-handle [arg0 : i64]) : i32 (:symbol "CloseHandle"))))

(cfg
  windows
  (unsafe
    (extern (fs-win-get-file-information [handle : i64] [info : (MutPtr u8)]) : i32 (:symbol "GetFileInformationByHandle"))))

;: Audited x64 `winternl.h` ABI for the one native NT boundary used by rooted
;: filesystem operations. Keep the pointer-shaped fields as integer words so
;: the representation stays explicit and the public surface does not expose
;: raw native pointers.
(defstruct FsWindowsUnicodeString
  (length u16)
  (maximum-length u16)
  (buffer i64))

;: Audited x64 `OBJECT_ATTRIBUTES` layout for rooted NT object lookup.
(defstruct FsWindowsObjectAttributes
  (length u32)
  (root-directory i64)
  (object-name i64)
  (attributes u32)
  (security-descriptor i64)
  (security-quality-of-service i64))

;: Audited x64 `IO_STATUS_BLOCK` layout for native filesystem completion data.
(defstruct FsWindowsIoStatusBlock
  (status-or-pointer i64)
  (information u64))

;: Stable, portable outcomes from the narrow native-create boundary. NTSTATUS
;: values are classified once inside this module and never enter diagnostics.
(defenum FsWindowsNtCreateResult
  (OkWindowsNtCreate i64)
  (WindowsNtCreateAlreadyExists)
  (WindowsNtCreateReparsePoint)
  (WindowsNtCreateNotFound)
  (WindowsNtCreateAccessDenied)
  (WindowsNtCreateWrongKind)
  (WindowsNtCreateInvalidName)
  (WindowsNtCreateNameTooLong)
  (WindowsNtCreateUnsupported)
  (WindowsNtCreateCancelled)
  (WindowsNtCreateFailed)
  (WindowsNtCreateSharingViolation))

;: Windows object-lookup flag for case-insensitive name matching.
(define fs-windows-obj-case-insensitive : u32
  (cast 64 : u32))

;: Windows object-lookup flag that rejects reparse points along the path.
(define fs-windows-obj-dont-reparse : u32
  (cast 4096 : u32))

;: Windows create option that opens a reparse point rather than its target.
(define fs-windows-file-open-reparse-point : u32
  (cast 2097152 : u32))

;: Windows create disposition that exclusively creates a new object.
(define fs-windows-file-create : u32
  (cast 2 : u32))

;: Windows create disposition that opens an existing object.
(define fs-windows-file-open : u32
  (cast 1 : u32))

;: Windows create option requiring the target to be a directory.
(define fs-windows-file-directory-file : u32
  (cast 1 : u32))

;: Windows create option requiring the target not to be a directory.
(define fs-windows-file-non-directory-file : u32
  (cast 64 : u32))

;: Windows create option for synchronous, non-alertable I/O.
(define fs-windows-file-synchronous-io-nonalert : u32
  (cast 32 : u32))

;: Windows normal-file attribute used when no special attribute is required.
(define fs-windows-file-attribute-normal : u32
  (cast 128 : u32))

;: Windows share-access flag permitting other readers.
(define fs-windows-file-share-read : u32
  (cast 1 : u32))

;: Windows share-access flag permitting other writers.
(define fs-windows-file-share-write : u32
  (cast 2 : u32))

;: Windows share-access flag permitting delete or rename operations.
(define fs-windows-file-share-delete : u32
  (cast 4 : u32))

;: Windows access right required for synchronous file handles.
(define fs-windows-synchronize : u32
  (cast 1048576 : u32))

;: Windows file access right for reading file data.
(define fs-windows-file-read-data : u32
  (cast 1 : u32))

;: Windows file access right for writing file data.
(define fs-windows-file-write-data : u32
  (cast 2 : u32))

;: Windows directory access right for listing child entries.
(define fs-windows-file-list-directory : u32
  (cast 1 : u32))

(cfg
  windows
  (unsafe
    (extern (fs-win-nt-create-file
      [file-handle : (MutPtr i64)]
      [desired-access : u32]
      [object-attributes : (MutPtr FsWindowsObjectAttributes)]
      [io-status-block : (MutPtr FsWindowsIoStatusBlock)]
      [allocation-size : i64]
      [file-attributes : u32]
      [share-access : u32]
      [create-disposition : u32]
      [create-options : u32]
      [ea-buffer : i64]
      [ea-length : u32]) : i32 (:symbol "NtCreateFile"))))

;: Return `result` through the aggregate return path for imported callers.
(define (windows-nt-create-result-normalize [result : FsWindowsNtCreateResult]) : FsWindowsNtCreateResult
  result)

;: Classify the private NTSTATUS result without exposing its numeric value.
(define (fs-windows-nt-create-result-from-status [status : i32] [handle : i64]) : FsWindowsNtCreateResult
  (cond
    ;; A completed open can return STATUS_OPLOCK_BREAK_IN_PROGRESS.
    [(and
        (or (= status (cast 0 : i32)) (= status (cast 0x108 : i32)))
        (!= handle -1)
        (!= handle 0))
      (OkWindowsNtCreate handle)]
    [(= status (cast 0xc0000035 : i32)) (WindowsNtCreateAlreadyExists)]
    [(or (= status (cast 0xc000050b : i32)) (= status (cast 0x104 : i32)))
      (WindowsNtCreateReparsePoint)]
    [(or (= status (cast 0xc0000034 : i32)) (= status (cast 0xc000003a : i32)))
      (WindowsNtCreateNotFound)]
    [(= status (cast 0xc0000043 : i32)) (WindowsNtCreateSharingViolation)]
    [(or (= status (cast 0xc0000022 : i32)) (= status (cast 0xc00000a2 : i32)))
      (WindowsNtCreateAccessDenied)]
    [(or (= status (cast 0xc00000ba : i32)) (= status (cast 0xc0000103 : i32)))
      (WindowsNtCreateWrongKind)]
    [(= status (cast 0xc0000033 : i32)) (WindowsNtCreateInvalidName)]
    [(= status (cast 0xc0000106 : i32)) (WindowsNtCreateNameTooLong)]
    [(or
        (= status (cast 0xc00000bb : i32))
        (= status (cast 0xc000000d : i32))
        (= status (cast 0xc0000010 : i32))
        (= status (cast 0xc0000002 : i32)))
      (WindowsNtCreateUnsupported)]
    [(= status (cast 0xc0000120 : i32)) (WindowsNtCreateCancelled)]
    [else (WindowsNtCreateFailed)]))

;: Return true when the native create operation produced an open handle.
(define (windows-nt-create-ok? [result : FsWindowsNtCreateResult]) : bool
  (match (windows-nt-create-result-normalize result)
    [(OkWindowsNtCreate _) true]
    [_ false]))

;: Return the open handle, or `fallback` for a classified failure.
(define (windows-nt-create-handle-or
  [result : FsWindowsNtCreateResult]
  [fallback : i64]) : i64
  (match (windows-nt-create-result-normalize result)
    [(OkWindowsNtCreate handle) handle]
    [_ fallback]))

;: Return true when exclusive creation found an existing name.
(define (windows-nt-create-already-exists? [result : FsWindowsNtCreateResult]) : bool
  (match (windows-nt-create-result-normalize result)
    [(WindowsNtCreateAlreadyExists) true]
    [_ false]))

;: Return true when native object resolution refused a reparse point.
(define (windows-nt-create-reparse-point? [result : FsWindowsNtCreateResult]) : bool
  (match (windows-nt-create-result-normalize result)
    [(WindowsNtCreateReparsePoint) true]
    [_ false]))

;: Return true when native object resolution found no matching name or path.
(define (windows-nt-create-not-found? [result : FsWindowsNtCreateResult]) : bool
  (match (windows-nt-create-result-normalize result)
    [(WindowsNtCreateNotFound) true]
    [_ false]))

;: Return true when native object resolution denied access.
(define (windows-nt-create-access-denied? [result : FsWindowsNtCreateResult]) : bool
  (match (windows-nt-create-result-normalize result)
    [(WindowsNtCreateAccessDenied) true]
    [(WindowsNtCreateSharingViolation) true]
    [_ false]))

;: Return true for an unclassified native failure.
(define (windows-nt-create-failed? [result : FsWindowsNtCreateResult]) : bool
  (match (windows-nt-create-result-normalize result)
    [(WindowsNtCreateFailed) true]
    [_ false]))

;: Invoke the one admitted ntdll boundary relative to an already-open root.
;: `name-byte-length` excludes any terminator and names UTF-16 bytes. Reparse
;: traversal is always disabled at both the object-manager and file-open layers.
(cfg
  windows
  (unsafe
    (define (windows-nt-create-file-relative
      [root-handle : i64]
      [name-buffer : (MutPtr u16)]
      [name-byte-length : u16]
      [desired-access : u32]
      [share-access : u32]
      [create-disposition : u32]
      [create-options : u32]) : FsWindowsNtCreateResult
      (let
        [name-address : i64
          (cast
            (unsafe
              (ptr->int (ptr-cast name-buffer : (Ptr u16))))
            : i64)]
        [name : FsWindowsUnicodeString
          (FsWindowsUnicodeString
            name-byte-length
            name-byte-length
            name-address)]
        [attributes : FsWindowsObjectAttributes
          (FsWindowsObjectAttributes
            (cast 48 : u32)
            root-handle
            (cast
              (unsafe
                (ptr->int (ptr-cast (ptr-addr-of name) : (Ptr u8))))
              : i64)
            (bit-or fs-windows-obj-case-insensitive fs-windows-obj-dont-reparse)
            0
            0)]
        [io-status : FsWindowsIoStatusBlock (FsWindowsIoStatusBlock 0 0)]
        [handle : i64 -1]
        [status : i32
          (unsafe
            (fs-win-nt-create-file
              (unsafe
                (ptr-addr-of handle))
              desired-access
              (unsafe
                (ptr-addr-of attributes))
              (unsafe
                (ptr-addr-of io-status))
              0
              fs-windows-file-attribute-normal
              share-access
              create-disposition
              (bit-or create-options fs-windows-file-open-reparse-point)
              0
              (cast 0 : u32)))]
        (fs-windows-nt-create-result-from-status status handle)))))

;: Windows `rename` replacement via MoveFileExW with MOVEFILE_REPLACE_EXISTING,
;: retrying transient failures.
(cfg
  windows
  (unsafe
    (define (fs-windows-rename [source : (Ptr u8)] [destination : (Ptr u8)]) : i32
      (let
        [wide-source : (__tl_dyn-array u16)
          (unsafe
            (io.windows-extended-path source))]
        [wide-destination : (__tl_dyn-array u16)
          (if (= (array-length wide-source) 0)
            (__tl_make-array u16 0)
            (unsafe
              (io.windows-extended-path destination)))]
        [attempt : i64 1]
        [done : bool false]
        [result : i32 (cast -1 : i32)]
        (while (not done)
          (if (or
            (= (array-length wide-destination) 0)
            (=
              (unsafe
                (fs-win-move-file-ex
                  (unsafe
                    (ptr-cast (__tl_array-data wide-source) : (Ptr u16)))
                  (unsafe
                    (ptr-cast (__tl_array-data wide-destination) : (Ptr u16)))
                  (cast 1 : i32)))
              (cast 0 : i32)))
            (let
              [code : i64 (cast (fs-win-get-last-error) : i64)]
              (if (and
                (fs-windows-transient-error-code? code)
                (< attempt fs-windows-transient-retry-attempts))
                (begin
                  (fs-windows-transient-retry-pause attempt)
                  (set! attempt (+ attempt 1)))
                (begin
                  (io.set-error-code
                    (fs-windows-nonzero-status (fs-windows-error-status code)))
                  (set! done true))))
            (begin
              (set! result (cast 0 : i32))
              (set! done true))))
        result))))

;; Win64 FILE_RENAME_INFO. The variable-length UTF-16 name begins at
;; first-unit, not after the padded struct.
(cfg
  windows
  (defstruct FsWindowsRenameInfo
    (flags u32)
    (root-directory i64)
    (name-bytes u32)
    (first-unit u16)))

(cfg
  windows
  (define fs-windows-rename-max-units : i64
    32767))

(cfg
  windows
  (define (fs-windows-atomic-path-status [path : (& str)]) : i64
    (cond
      [(or
          (io.empty-path? path)
          (>= (string.index-of-byte path 0 (cast 0 : u8)) 0))
        io.io-status-invalid]
      ;; A native codepage uses at most four bytes per UTF-16 unit.
      [(>= (string.string-length path) (* 4 fs-windows-rename-max-units))
        io.io-status-name-too-long]
      [else 0])))

(cfg
  windows
  (unsafe
    (define (fs-windows-legacy-atomic-replace
      [source : (Ptr u16)]
      [destination : (Ptr u16)]) : i64
      (unsafe
        (if (= (fs-win-move-file-ex source destination (cast 9 : i32)) 0)
          (fs-windows-nonzero-status (fs-windows-last-error-status))
          0)))))

;: Return the UTF-16 units, terminator included, of the full Win32 path that
;: `path` names in the file-API code page, or zero when it does not resolve.
(cfg
  windows
  (define (windows-full-path-units [path : (& str)]) : i64
    (unsafe
      (let
        [bytes : (__tl_dyn-array u8) (io.c-string path)]
        [wide : (__tl_dyn-array u16)
          (io.windows-extended-path (io.array-const-ptr bytes))]
        [units : i64 (array-length wide)]
        (cond
          [(<= units 1) 0]
          ;; `\\?\UNC\` stands for the two leading separators of `\\server`.
          [(and
              (> units 8)
              (= (array-ref wide 4) (cast 85 : u16))
              (= (array-ref wide 5) (cast 78 : u16))
              (= (array-ref wide 6) (cast 67 : u16))
              (= (array-ref wide 7) (cast 92 : u16)))
            (- units 6)]
          [(= (array-ref wide 2) (cast 63 : u16)) (- units 4)]
          [else units])))))

;; Both native statuses are captured at their calls. A primary rename error
;; survives cleanup. A negative status reports a close failure after commit.
(cfg
  windows
  (unsafe
    (define (fs-windows-finish-atomic-replace
      [rename-error : i64]
      [close-error : i64]
      [source : (Ptr u16)]
      [destination : (Ptr u16)]) : i64
      (unsafe
        (cond
          [(= rename-error 0) (- 0 close-error)]
          ;; An older host or filesystem can reject a validated request with
          ;; ERROR_INVALID_PARAMETER. Its fallback cannot replace open files.
          [(and (= rename-error 87) (= close-error 0))
            (fs-windows-legacy-atomic-replace source destination)]
          [else (fs-windows-error-status rename-error)])))))

(cfg
  windows
  (unsafe
    (define (fs-windows-replace-with-info
      [source : (Ptr u16)]
      [destination : (Ptr u16)]
      [info : (MutPtr FsWindowsRenameInfo)]
      [size : i64]) : i64
      (unsafe
        (let
          ;; FILE_FLAG_OPEN_REPARSE_POINT renames the source directory entry
          ;; even when it is a symbolic link.
          [handle : i64 (io.io-win-create-file source 0x10000 7 0 3 0x200000 0)]
          (when
            (= handle -1)
            (return (fs-windows-nonzero-status (fs-windows-last-error-status))))
          (let
            [rename-error : i64
              (if (=
                (fs-win-set-file-information
                  handle
                  (cast 22 : i32)
                  (ptr-cast info : (Ptr u8))
                  (cast size : u32))
                0)
                (cast (cast (fs-win-get-last-error) : u32) : i64)
                0)]
            [close-error : i64
              (if (= (fs-win-close-handle handle) 0)
                (cast (cast (fs-win-get-last-error) : u32) : i64)
                0)]
            (fs-windows-finish-atomic-replace
              rename-error
              close-error
              source
              destination)))))))

;; Both paths take the extended-length form, so neither is limited to MAX_PATH.
(cfg
  windows
  (unsafe
    (define (fs-windows-atomic-replace
      [source : (Ptr u8)]
      [destination : (Ptr u8)]) : i64
      (unsafe
        (let
          [wide-source : (__tl_dyn-array u16)
            (unsafe
              (io.windows-extended-path source))]
          (when
            (= (array-length wide-source) 0)
            (return (fs-windows-nonzero-status (fs-windows-last-error-status))))
          (let
            [wide : (__tl_dyn-array u16)
              (unsafe
                (io.windows-extended-path destination))]
            (when
              (= (array-length wide) 0)
              (return
                (fs-windows-nonzero-status (fs-windows-last-error-status))))
            (let
              [units : i64 (array-length wide)]
              [name-offset : i64
                (comptime (offset-of (type FsWindowsRenameInfo) first-unit))]
              [size : i64 (+ name-offset (* 2 units))]
              [storage : (__tl_dyn-array u64)
                (__tl_make-array u64 (/ (+ size 7) 8))]
              [info : (MutPtr FsWindowsRenameInfo)
                (ptr-cast
                  (__tl_array-data storage)
                  : (MutPtr FsWindowsRenameInfo))]
              [name : (MutPtr u16)
                (ptr-cast
                  (ptr-offset (ptr-cast info : (MutPtr u8)) name-offset)
                  : (MutPtr u16))]
              [i : i64 0]
              (while (< i units)
                (ptr-write! (ptr-offset name i) (array-ref wide i))
                (+= i 1))
              ;; FILE_RENAME_FLAG_REPLACE_IF_EXISTS | FILE_RENAME_FLAG_POSIX_SEMANTICS
              (set! (deref info).flags (cast 3 : u32))
              (set! (deref info).root-directory 0)
              ;; The name length excludes the terminator.
              (set! (deref info).name-bytes (cast (* 2 (- units 1)) : u32))
              (fs-windows-replace-with-info
                (unsafe
                  (ptr-cast (__tl_array-data wide-source) : (Ptr u16)))
                (unsafe
                  (ptr-cast (__tl_array-data wide) : (Ptr u16)))
                info
                size))))))))

;: Convert a zero-success C result into the current host error code.
(define (status-from-result [result : i64]) : i64
  (if (= result 0)
    0
    (io.last-error-code)))

;: Create an owned path string as a directory and return a host status code.
(define (mkdir-status-owned [path : String]) : i64
  (let
    [path-bytes : (__tl_dyn-array u8) (io.c-string path)]
    [path-ptr : (Ptr u8) (io.array-const-ptr path-bytes)]
    (status-from-result
      (cfg
        windows
        (cast
          (unsafe
            (fs-windows-mkdir path-ptr))
          : i64)
        (unsafe
          (linux-syscall-mkdir path-ptr 448))))))

;: Return the host status code for creating a directory.
(define (mkdir-status [path : (& path str)]) : i64
  (let
    [path-text : String (string.copy path)]
    (mkdir-status-owned path-text)))

;: Remove an owned path string as a file and return a host status code.
(define (remove-file-status-owned [path : String]) : i64
  (let
    [path-bytes : (__tl_dyn-array u8) (io.c-string path)]
    [path-ptr : (Ptr u8) (io.array-const-ptr path-bytes)]
    (status-from-result
      (cfg
        windows
        (cast
          (unsafe
            (fs-windows-unlink path-ptr))
          : i64)
        (unsafe
          (linux-syscall-unlink path-ptr))))))

;: Return the host status code for removing a file.
(define (remove-file-status [path : (& path str)]) : i64
  (let
    [path-text : String (string.copy path)]
    (remove-file-status-owned path-text)))

;: Remove an owned path string as an empty directory and return a host status code.
(define (remove-dir-status-owned [path : String]) : i64
  (let
    [path-bytes : (__tl_dyn-array u8) (io.c-string path)]
    [path-ptr : (Ptr u8) (io.array-const-ptr path-bytes)]
    (status-from-result
      (cfg
        windows
        (cast
          (unsafe
            (fs-windows-rmdir path-ptr))
          : i64)
        (unsafe
          (linux-syscall-rmdir path-ptr))))))

;: Return the host status code for removing an empty directory.
(define (remove-dir-status [path : (& path str)]) : i64
  (let
    [path-text : String (string.copy path)]
    (remove-dir-status-owned path-text)))

;: Rename owned source and destination path strings and return a host status code.
(define (rename-status-owned [source : String] [destination : String]) : i64
  (let
    [source-bytes : (__tl_dyn-array u8) (io.c-string source)]
    [destination-bytes : (__tl_dyn-array u8) (io.c-string destination)]
    (status-from-result
      (cfg
        windows
        (cast
          (unsafe
            (fs-windows-rename
              (io.array-const-ptr source-bytes)
              (io.array-const-ptr destination-bytes)))
          : i64)
        (unsafe
          (linux-syscall-rename
            (io.array-const-ptr source-bytes)
            (io.array-const-ptr destination-bytes)))))))

;: Return the host status code for renaming a path.
(define (rename-status
  [source : (& source str)]
  [destination : (& destination str)]) : i64
  (let
    [source-text : String (string.copy source)]
    [destination-text : String (string.copy destination)]
    (rename-status-owned source-text destination-text)))

;: Atomically replace an owned destination path with an owned sibling source.
;: A negative Windows status means the rename committed and closing the
;: source handle failed.
(define (atomic-replace-status-owned [source : String] [destination : String]) : i64
  (cfg
    windows
    (let
      [source-status : i64 (fs-windows-atomic-path-status (& source))]
      [destination-status : i64 (fs-windows-atomic-path-status (& destination))]
      (cond
        [(not (= source-status 0)) source-status]
        [(not (= destination-status 0)) destination-status]
        [else
          (with-arena
            scratch
            (let
              [source-bytes : (__tl_dyn-array u8) (io.c-string (& source))]
              [destination-bytes : (__tl_dyn-array u8)
                (io.c-string (& destination))]
              (unsafe
                (fs-windows-atomic-replace
                  (io.array-const-ptr source-bytes)
                  (io.array-const-ptr destination-bytes)))))]))
    (let
      [source-bytes : (__tl_dyn-array u8) (io.c-string source)]
      [destination-bytes : (__tl_dyn-array u8) (io.c-string destination)]
      (status-from-result
        (unsafe
          (linux-syscall-rename
            (io.array-const-ptr source-bytes)
            (io.array-const-ptr destination-bytes)))))))

;: Negative handle returned when a non-blocking lock is held elsewhere.
(define file-lock-busy-status : i64
  -2147418113)

;: Open `path` and lock it whole. `mode` 0 is shared and blocking, 1 is
;: exclusive and non-blocking, 2 is exclusive and blocking. Only a Linux
;: shared lock omits close-on-exec, so spawned children inherit its open file
;: description and keep the lock after the opener exits. Windows lock handles
;: are not inheritable, so the lock is released when the opener exits even if
;: its children live on.
(unsafe
  (define (file-lock-open-mode [path : String] [mode : i64]) : i64
    (cfg
      windows
      (let
        [path-bytes : (__tl_dyn-array u8) (io.c-string path)]
        [handle : i64
          (unsafe
            (io.windows-create-file
              (io.array-const-ptr path-bytes)
              0xc0000000
              7
              0
              4
              0x80
              0))]
        (if (= handle -1)
          (- 0 (fs-windows-last-error-status))
          (let
            [overlapped : (__tl_dyn-array u8) (__tl_make-array u8 32)]
            [locked : i32
              (unsafe
                (fs-win-lock-file-ex
                  handle
                  (cast
                    (if (= mode 0)
                      0
                      (if (= mode 1)
                        3
                        2))
                    : i32)
                  (cast 0 : i32)
                  (cast 1 : i32)
                  (cast 0 : i32)
                  (io.array-ptr overlapped)))]
            (if (= locked (cast 0 : i32))
              (let
                [code : i64 (cast (fs-win-get-last-error) : i64)]
                (unsafe
                  (fs-win-close-handle handle))
                (if (and (= mode 1) (= code 33))
                  file-lock-busy-status
                  (- 0 (fs-windows-error-status code))))
              handle))))
      (let
        [path-bytes : (__tl_dyn-array u8) (io.c-string path)]
        [fd : i64
          (unsafe
            (io.linux-syscall-open
              (io.array-const-ptr path-bytes)
              (if (= mode 0)
                66
                524354)
              384))]
        (if (< fd 0)
          (- 0 (io.last-error-code))
          (let
            [status : i64
              (unsafe
                (linux-syscall-flock
                  fd
                  (if (= mode 0)
                    1
                    (if (= mode 1)
                      6
                      2))))]
            (if (< status 0)
              (let
                [error-status : i64 (io.last-error-code)]
                (unsafe
                  (io.linux-syscall-close fd))
                (if (and (= mode 1) (= error-status 11))
                  file-lock-busy-status
                  (- 0 error-status)))
              fd)))))))

;: Acquire a blocking crash-released advisory lock on an owned path.
(unsafe
  (define (file-lock-open-owned [path : String]) : i64
    (unsafe
      (file-lock-open-mode path 2))))

;: Release an advisory file lock and close its host handle.
(unsafe
  (define (file-lock-close-status [handle : i64]) : i64
    (cfg
      windows
      (let
        [overlapped : (__tl_dyn-array u8) (__tl_make-array u8 32)]
        [unlocked : i32
          (unsafe
            (fs-win-unlock-file-ex
              handle
              (cast 0 : i32)
              (cast 1 : i32)
              (cast 0 : i32)
              (io.array-ptr overlapped)))]
        [unlock-status : i64
          (if (= unlocked (cast 0 : i32))
            (fs-windows-last-error-status)
            0)]
        [closed : i32
          (unsafe
            (fs-win-close-handle handle))]
        (if (not (= unlock-status 0))
          unlock-status
          (if (= closed (cast 0 : i32))
            (fs-windows-last-error-status)
            0)))
      (let
        [unlock-status : i64
          (unsafe
            (linux-syscall-flock handle 8))]
        [unlock-error : i64
          (if (< unlock-status 0)
            (io.last-error-code)
            0)]
        [close-status : i64
          (unsafe
            (io.linux-syscall-close handle))]
        (if (not (= unlock-error 0))
          unlock-error
          (if (< close-status 0)
            (io.last-error-code)
            0))))))

;: Return the host process id.
(define (process-id) : i64
  (cfg
    windows
    (cast (fs-windows-get-current-process-id) : i64)
    (linux-syscall-getpid)))

;: Linux `AT_FDCWD` for path-relative `openat`.
(define fs-linux-at-fdcwd : i64
  -100)

;: Linux `O_DIRECTORY`, requiring the opened path to be a directory.
(define fs-linux-open-directory : i64
  65536)

;: Directory enumeration scratch buffer size used by the former backend runtime.
(define fs-read-dir-buffer-size : i64
  32768)

;: Size of the Windows `WIN32_FIND_DATAW` structure used by FindFirstFileW.
(define fs-windows-find-data-size : i64
  592)

;: Offset of `cFileName` within `WIN32_FIND_DATAW`.
(define fs-windows-find-data-name-offset : i64
  44)

;: Byte capacity of `WIN32_FIND_DATAW.cFileName` including its terminator.
(define fs-windows-find-data-name-capacity : i64
  520)

;: Byte capacity for a `cFileName` converted to the file-API code page: at most
;: three bytes per UTF-16 unit before the terminator.
(define fs-windows-find-name-byte-capacity : i64
  778)

;: Byte offset of `d_name` within a Linux `linux_dirent64` record.
(define fs-linux-dirent-name-offset : i64
  19)

;: Smallest `linux_dirent64` record that can contain a NUL-terminated name.
(define fs-linux-dirent-min-size : i64
  20)

;: Read one byte from a C string-like pointer as an integer. The caller must
;: prove that `offset` selects a live initialized byte in the allocation.
(unsafe
  (define (c-string-byte [ptr : (Ptr u8)] [offset : i64]) : i64
    (cast
      (unsafe
        (ptr-read (ptr-offset ptr offset)))
      : i64)))

;: Return true when a directory entry name is `.` or `..`. The caller must
;: provide at least three readable initialized bytes or an earlier NUL.
(unsafe
  (define (read-dir-dot-entry? [name : (Ptr u8)]) : bool
    (if (!=
      (unsafe
        (stdlib.fs.c-string-byte name 0))
      46)
      false
      (let
        [second : i64
          (unsafe
            (stdlib.fs.c-string-byte name 1))]
        (if (= second 0)
          true
          (if (= second 46)
            (=
              (unsafe
                (stdlib.fs.c-string-byte name 2))
              0)
            false))))))

;: Append one non-dot entry name plus a newline to `out`. The caller must
;: provide a live initialized NUL-terminated byte sequence.
(unsafe
  (define (read-dir-append-entry!
    [out : (&mut out byte_buf_core.ByteBufBuilder)]
    [name : (Ptr u8)]) : unit
    (if (unsafe
      (stdlib.fs.read-dir-dot-entry? name))
      unit
      (let
        [i : i64 0]
        [done : bool false]
        (while (not done)
          (let
            [byte : u8
              (unsafe
                (ptr-read (ptr-offset name i)))]
            (if (= (cast byte : i64) 0)
              (set! done true)
              (begin
                (__tl_array-push! out.slots byte)
                (set! i (+ i 1))))))
        (__tl_array-push! out.slots (cast 10 : u8))))))

;: Append a raw entry name only when its terminator occurs within `capacity`.
;: The caller must prove that `name` addresses that many initialized bytes.
(unsafe
  (define (read-dir-append-bounded-entry!
    [out : (&mut out byte_buf_core.ByteBufBuilder)]
    [name : (Ptr u8)]
    [capacity : i64]
    [separator : u8]) : bool
    (if (<= capacity 0)
      false
      (let
        [len : i64 0]
        [terminated : bool false]
        (while (and (< len capacity) (not terminated))
          (if (=
            (unsafe
              (c-string-byte name len))
            0)
            (set! terminated true)
            (set! len (+ len 1))))
        (if (not terminated)
          false
          (let
            [dot-entry : bool
              (or
                (and
                  (= len 1)
                  (=
                    (unsafe
                      (c-string-byte name 0))
                    46))
                (and
                  (= len 2)
                  (=
                    (unsafe
                      (c-string-byte name 0))
                    46)
                  (=
                    (unsafe
                      (c-string-byte name 1))
                    46)))]
            (if dot-entry
              true
              (let
                [index : i64 0]
                (while (< index len)
                  (__tl_array-push!
                    out.slots
                    (cast
                      (unsafe
                        (c-string-byte name index))
                      : u8))
                  (set! index (+ index 1)))
                (__tl_array-push! out.slots separator)
                true))))))))

;: A complete directory scan payload or the status of a failed scan.
(defenum FsDirectoryPayload
  (DirectoryPayload String)
  (DirectoryError i64))

;: Convert the accumulated directory entry bytes into a String.
(define (read-dir-bytes-string [out : (&mut out byte_buf_core.ByteBufBuilder)]) : String
  (set! out.len (array-length out.slots))
  (byte_buf_core.byte-buf-builder-finish-string (& out)))

;: Read the Linux `d_reclen` field from a `linux_dirent64` record.
(cfg
  (not windows)
  (unsafe
    (define (linux-dirent-reclen [base : (Ptr u8)] [offset : i64]) : i64
      (let
        [low : i64
          (unsafe
            (c-string-byte base (+ offset 16)))]
        [high : i64
          (unsafe
            (c-string-byte base (+ offset 17)))]
        (bit-or low (shl high 8))))))

;: Return the Linux `d_name` pointer from a `linux_dirent64` record.
(cfg
  (not windows)
  (unsafe
    (define (linux-dirent-name [base : (Ptr u8)] [offset : i64]) : (Ptr u8)
      (unsafe
        (ptr-offset base (+ offset fs-linux-dirent-name-offset))))))

;: Open an owned path as a Linux directory.
(cfg
  (not windows)
  (unsafe
    (define (linux-open-dir-owned [path : String]) : i64
      (let
        [path-bytes : (__tl_dyn-array u8) (io.c-string path)]
        (unsafe
          (linux-syscall-openat
            fs-linux-at-fdcwd
            (io.array-const-ptr path-bytes)
            fs-linux-open-directory
            0))))))

;: Return the Linux host status code for opening and closing a directory.
(cfg
  (not windows)
  (define (linux-read-dir-status [path : String]) : i64
    (let
      [fd : i64
        (unsafe
          (linux-open-dir-owned path))]
      (if (< fd 0)
        (io.last-error-code)
        (status-from-result
          (unsafe
            (io.linux-syscall-close fd)))))))

;: Append entries from one Linux getdents64 buffer page.
(cfg
  (not windows)
  (define (linux-read-dir-append-page!
    [buf : (__tl_dyn-array u8)]
    [read-count : i64]
    [out : (&mut out byte_buf_core.ByteBufBuilder)]
    [separator : u8]) : bool
    (let
      [buffer-len : i64 (array-length buf)]
      [base : (Ptr u8) (io.array-const-ptr buf)]
      [offset : i64 0]
      (if (or (< read-count 0) (> read-count buffer-len))
        false
        (begin
          (while (< offset read-count)
            (let
              [remaining : i64 (- read-count offset)]
              (when (< remaining fs-linux-dirent-min-size) (return false))
              (let
                [reclen : i64
                  (unsafe
                    (linux-dirent-reclen base offset))]
                (when
                  (or (< reclen fs-linux-dirent-min-size) (> reclen remaining))
                  (return false))
                (when
                  (not
                    (unsafe
                      (read-dir-append-bounded-entry!
                        out
                        (unsafe
                          (linux-dirent-name base offset))
                        (- reclen fs-linux-dirent-name-offset)
                        separator)))
                  (return false))
                (set! offset (+ offset reclen)))))
          true)))))

;: List a retained readable directory descriptor. The caller owns its close.
(cfg
  (not windows)
  (unsafe
    (define (linux-read-dir-fd [fd : i64] [separator : u8] [byte-limit : i64]) : FsDirectoryPayload
      (let
        [buf : (__tl_dyn-array u8) (__tl_make-array u8 fs-read-dir-buffer-size)]
        [out : byte_buf_core.ByteBufBuilder
          (byte_buf_core.ByteBufBuilder (__tl_make-array u8 0) 0)]
        (while true
          (let
            [count : i64
              (unsafe
                (linux-syscall-getdents64
                  fd
                  (io.array-ptr buf)
                  fs-read-dir-buffer-size))]
            (cond
              [(< count 0) (return (DirectoryError (io.last-error-code)))]
              [(= count 0)
                (return (DirectoryPayload (read-dir-bytes-string (&mut out))))]
              [(not
                  (linux-read-dir-append-page!
                    (clone.deep buf)
                    count
                    (&mut out)
                    separator))
                (return (DirectoryError io.io-status-io-error))]
              [(> (array-length out.slots) byte-limit)
                (return (DirectoryError io.io-status-io-error))]
              [else unit])))
        (DirectoryError io.io-status-io-error)))))

;: Return the Linux directory listing payload.
(cfg
  (not windows)
  (define (linux-read-dir [path : String] [separator : u8]) : FsDirectoryPayload
    (let
      [fd : i64
        (unsafe
          (linux-open-dir-owned path))]
      (when (< fd 0) (return (DirectoryError (io.last-error-code))))
      (let
        [payload : FsDirectoryPayload
          (unsafe
            (linux-read-dir-fd fd separator 9223372036854775807))]
        [close-status : i64
          (status-from-result
            (unsafe
              (io.linux-syscall-close fd)))]
        (match payload
          [(DirectoryError status) (DirectoryError status)]
          [(DirectoryPayload entries)
            (if (= close-status io.io-status-ok)
              (DirectoryPayload entries)
              (DirectoryError close-status))])))))

;: Map a Windows `GetLastError` value to an errno-style stdlib status.
(cfg
  windows
  (define (fs-windows-error-status [code : i64]) : i64
    (cond
      [(= code 2) io.io-status-not-found]
      [(= code 3) io.io-status-not-directory]
      [(= code 5) io.io-status-permission-denied]
      [(= code 87) io.io-status-invalid]
      [(= code 123) io.io-status-invalid]
      [(= code 161) io.io-status-invalid]
      [(= code 206) io.io-status-name-too-long]
      [(= code 267) io.io-status-not-directory]
      [(= code 80) fs-status-already-exists]
      [(= code 183) fs-status-already-exists]
      [else code])))

;: Map the current Windows `GetLastError` value to an errno-style stdlib status.
(cfg
  windows
  (define (fs-windows-last-error-status) : i64
    (fs-windows-error-status (cast (fs-win-get-last-error) : i64))))

;: Return an I/O error status when Windows reported no concrete code.
(cfg
  windows
  (define (fs-windows-nonzero-status [status : i64]) : i64
    (if (= status io.io-status-ok)
      io.io-status-io-error
      status)))

;: Build the `path\*` search pattern expected by FindFirstFileW.
(cfg
  windows
  (define (fs-windows-read-dir-pattern [path : String]) : String
    (str_cat.str-cat path "\\*")))

;: Convert `WIN32_FIND_DATAW.cFileName` into `name` in the file-API code page.
;: Returns the converted byte count including the terminator, or zero.
(cfg
  windows
  (unsafe
    (define (fs-windows-find-data-name
      [data : (MutPtr u8)]
      [name : (MutPtr u8)]) : i64
      (unsafe
        (cast
          (fs-win-wide-char-to-multi-byte
            (io.windows-file-api-codepage)
            (cast 0 : u32)
            (ptr-cast
              (ptr-offset data fs-windows-find-data-name-offset)
              : (Ptr u16))
            -1
            name
            (cast fs-windows-find-name-byte-capacity : i32)
            0
            0)
          : i64)))))

;: Return the Windows host status code for opening and closing a directory scan.
(cfg
  windows
  (define (fs-windows-read-dir-status [path : String]) : i64
    (let
      [pattern : String (fs-windows-read-dir-pattern path)]
      [pattern-bytes : (__tl_dyn-array u8) (io.c-string pattern)]
      [wide : (__tl_dyn-array u16)
        (unsafe
          (io.windows-extended-path (io.array-const-ptr pattern-bytes)))]
      [data : (__tl_dyn-array u8)
        (__tl_make-array u8 fs-windows-find-data-size)]
      [handle : i64
        (if (= (array-length wide) 0)
          -1
          (unsafe
            (fs-win-find-first-file
              (unsafe
                (ptr-cast (__tl_array-data wide) : (Ptr u16)))
              (io.array-ptr data))))]
      (if (= handle -1)
        (fs-windows-nonzero-status (fs-windows-last-error-status))
        (if (=
          (unsafe
            (fs-win-find-close handle))
          (cast 0 : i32))
          (fs-windows-nonzero-status (fs-windows-last-error-status))
          io.io-status-ok)))))

;: Return the Windows directory listing payload.
(cfg
  windows
  (define (fs-windows-read-dir [path : String] [separator : u8]) : FsDirectoryPayload
    (let
      [pattern : String (fs-windows-read-dir-pattern path)]
      [pattern-bytes : (__tl_dyn-array u8) (io.c-string pattern)]
      [wide : (__tl_dyn-array u16)
        (unsafe
          (io.windows-extended-path (io.array-const-ptr pattern-bytes)))]
      [data : (__tl_dyn-array u8)
        (__tl_make-array u8 fs-windows-find-data-size)]
      [name : (__tl_dyn-array u8)
        (__tl_make-array u8 fs-windows-find-name-byte-capacity)]
      [out : byte_buf_core.ByteBufBuilder
        (byte_buf_core.ByteBufBuilder (__tl_make-array u8 0) 0)]
      [handle : i64
        (if (= (array-length wide) 0)
          -1
          (unsafe
            (fs-win-find-first-file
              (unsafe
                (ptr-cast (__tl_array-data wide) : (Ptr u16)))
              (io.array-ptr data))))]
      (if (= handle -1)
        (DirectoryError
          (fs-windows-nonzero-status (fs-windows-last-error-status)))
        (let
          [done : bool false]
          [status : i64 io.io-status-ok]
          (while (not done)
            (if (unsafe
              (read-dir-append-bounded-entry!
                (&mut out)
                (io.array-const-ptr name)
                (unsafe
                  (fs-windows-find-data-name
                    (io.array-ptr data)
                    (io.array-ptr name)))
                separator))
              (if (=
                (unsafe
                  (fs-win-find-next-file handle (io.array-ptr data)))
                (cast 0 : i32))
                (let
                  [code : i64 (cast (fs-win-get-last-error) : i64)]
                  ;; ERROR_NO_MORE_FILES is the normal end of enumeration.
                  (unless
                    (= code 18)
                    (set!
                      status
                      (fs-windows-nonzero-status (fs-windows-error-status code))))
                  (set! done true))
                unit)
              (begin
                (set! status io.io-status-io-error)
                (set! done true))))
          (let
            [closed : i32
              (unsafe
                (fs-win-find-close handle))]
            (cond
              [(!= status io.io-status-ok) (DirectoryError status)]
              [(= closed (cast 0 : i32))
                (DirectoryError
                  (fs-windows-nonzero-status (fs-windows-last-error-status)))]
              [else (DirectoryPayload (read-dir-bytes-string (&mut out)))])))))))

;: Return the host status code for reading a directory listing.
(define (read-dir-status [path : String]) : i64
  (cfg windows (fs-windows-read-dir-status path) (linux-read-dir-status path)))

;: Return the newline-delimited host directory listing payload.
(define (read-dir [path : String]) : String
  (match (read-dir-payload path (cast '\n' : u8))
    [(DirectoryPayload entries) entries]
    [(DirectoryError _) ""]))

;: Scan a directory once, separating names by the requested byte.
(define (read-dir-payload [path : String] [separator : u8]) : FsDirectoryPayload
  (cfg
    windows
    (fs-windows-read-dir path separator)
    (linux-read-dir path separator)))

;: Status sentinel for regular files returned by `file-kind-status`.
(define fs-file-kind-regular-code : i64
  -1)

;: Status sentinel for directories returned by `file-kind-status`.
(define fs-file-kind-directory-code : i64
  -2)

;: Status sentinel for filesystem nodes that are neither files nor directories.
(define fs-file-kind-other-code : i64
  -3)

;: Private result tuple for a filesystem metadata probe.
(defstruct FsFileMetadataProbe
  (status i64)
  (kind i64)
  (size i64)
  (mode i64))

;: Byte size of the Windows `WIN32_FILE_ATTRIBUTE_DATA` buffer.
(define fs-windows-file-attribute-data-size : i64
  40)

;: Windows file attribute bit that marks a directory.
(define fs-windows-file-attribute-directory : i64
  16)

;: Windows file attribute bit that marks a symbolic link or junction.
(define fs-windows-file-attribute-reparse-point : i64
  1024)

;: Byte offset of `dwFileAttributes` in `WIN32_FILE_ATTRIBUTE_DATA`.
(define fs-windows-file-attributes-offset : i64
  0)

;: Byte offset of `nFileSizeHigh` in `WIN32_FILE_ATTRIBUTE_DATA`.
(define fs-windows-file-size-high-offset : i64
  28)

;: Byte offset of `nFileSizeLow` in `WIN32_FILE_ATTRIBUTE_DATA`.
(define fs-windows-file-size-low-offset : i64
  32)

;: Read a `u32` field from a metadata buffer at a byte offset. The caller must
;: prove extent, alignment, target layout, initialization, and lifetime.
(unsafe
  (define (metadata-read-u32-at [base : (MutPtr u8)] [offset : i64]) : u32
    (unsafe
      (ptr-read (ptr-cast (ptr-offset base offset) : (Ptr u32))))))

;: Read an `i64` field from a metadata buffer at a byte offset. The caller must
;: prove extent, alignment, target layout, initialization, and lifetime.
(unsafe
  (define (metadata-read-i64-at [base : (MutPtr u8)] [offset : i64]) : i64
    (unsafe
      (ptr-read (ptr-cast (ptr-offset base offset) : (Ptr i64))))))

;: Decode one little-endian byte field from an owned metadata buffer.
(define (metadata-byte-at
  [bytes : (& bytes (__tl_dyn-array u8))]
  [offset : i64]) : u64
  (cast (array-ref bytes offset) : u64))

;: Decode a little-endian `u32` from an owned metadata buffer. Bounds are
;: checked by `array-ref`, and byte decoding has no alignment requirement.
(define (metadata-read-u32-from
  [bytes : (& bytes (__tl_dyn-array u8))]
  [offset : i64]) : u32
  (cast
    (+
      (metadata-byte-at bytes offset)
      (+
        (shl (metadata-byte-at bytes (+ offset 1)) 8)
        (+
          (shl (metadata-byte-at bytes (+ offset 2)) 16)
          (shl (metadata-byte-at bytes (+ offset 3)) 24))))
    : u32))

;: Decode a little-endian `i64` from an owned metadata buffer. Bounds are
;: checked by `array-ref`, and byte decoding has no alignment requirement.
(define (metadata-read-i64-from
  [bytes : (& bytes (__tl_dyn-array u8))]
  [offset : i64]) : i64
  (cast
    (+
      (metadata-byte-at bytes offset)
      (+
        (shl (metadata-byte-at bytes (+ offset 1)) 8)
        (+
          (shl (metadata-byte-at bytes (+ offset 2)) 16)
          (+
            (shl (metadata-byte-at bytes (+ offset 3)) 24)
            (+
              (shl (metadata-byte-at bytes (+ offset 4)) 32)
              (+
                (shl (metadata-byte-at bytes (+ offset 5)) 40)
                (+
                  (shl (metadata-byte-at bytes (+ offset 6)) 48)
                  (shl (metadata-byte-at bytes (+ offset 7)) 56))))))))
    : i64))

;: Linux `newfstatat(dirfd, path, statbuf, flags)` syscall.
(cfg
  (not windows)
  (unsafe
    (define (linux-syscall-newfstatat
      [dirfd : i64]
      [path : (Ptr u8)]
      [statbuf : (MutPtr u8)]
      [flags : i64]) : i64
      (io.linux-syscall-status
        (unsafe
          (syscall
            262
            dirfd
            (io.linux-ptr-arg path)
            (io.linux-ptr-arg
              (unsafe
                (ptr-cast statbuf : (Ptr u8))))
            flags))))))

(cfg
  (not windows)
  (define fs-linux-stat-buffer-size : i64
    160))
(cfg
  (not windows)
  (define fs-linux-stat-device-offset : i64
    0))
(cfg
  (not windows)
  (define fs-linux-stat-inode-offset : i64
    8))
(cfg
  (not windows)
  (define fs-linux-at-empty-path : i64
    4096))
(cfg
  (not windows)
  (define fs-linux-stat-mode-offset : i64
    24))
(cfg
  (not windows)
  (define fs-linux-stat-size-offset : i64
    48))
(cfg
  (not windows)
  (define fs-linux-stat-mode-kind-mask : i64
    61440))
(cfg
  (not windows)
  (define fs-linux-stat-regular-mode : i64
    32768))
(cfg
  (not windows)
  (define fs-linux-stat-directory-mode : i64
    16384))
(cfg
  (not windows)
  (define fs-linux-at-symlink-nofollow : i64
    256))

(cfg
  (not windows)
  (define (linux-file-kind-from-mode [mode : i64]) : i64
    (let
      [kind : i64 (bit-and mode fs-linux-stat-mode-kind-mask)]
      (if (= kind fs-linux-stat-regular-mode)
        fs-file-kind-regular-code
        (if (= kind fs-linux-stat-directory-mode)
          fs-file-kind-directory-code
          fs-file-kind-other-code)))))

(cfg
  (not windows)
  (unsafe
    (define (linux-file-metadata-probe [path : (Ptr u8)] [no-follow : bool]) : FsFileMetadataProbe
      (let
        [statbuf : (__tl_dyn-array u8)
          (__tl_make-array u8 fs-linux-stat-buffer-size)]
        [statptr : (MutPtr u8) (io.array-ptr statbuf)]
        [status : i64
          (status-from-result
            (unsafe
              (linux-syscall-newfstatat
                fs-linux-at-fdcwd
                path
                statptr
                (if no-follow
                  fs-linux-at-symlink-nofollow
                  0))))]
        (if (= status io.io-status-ok)
          (let
            [mode : i64
              (cast
                (metadata-read-u32-from (& statbuf) fs-linux-stat-mode-offset)
                : i64)]
            [kind : i64 (linux-file-kind-from-mode mode)]
            (FsFileMetadataProbe
              status
              kind
              (if (= kind fs-file-kind-regular-code)
                (metadata-read-i64-from (& statbuf) fs-linux-stat-size-offset)
                0)
              mode))
          (FsFileMetadataProbe status status 0 0))))))

;: On Linux, check whether a path resolves to the same object as stdout,
;: including when stdout is redirected. Probe both sides without opening
;: the destination for writing.
;; lint-allow: unused-variable -- Linux-only path probe
(define (path-refers-to-stdout? [path : (& str)]) : bool
  (cfg
    windows
    false
    (with-scratch
      (let
        [path-bytes : (__tl_dyn-array u8) (io.c-string path)]
        [empty-path : (__tl_dyn-array u8) (io.c-string "")]
        [path-stat : (__tl_dyn-array u8)
          (__tl_make-array u8 fs-linux-stat-buffer-size)]
        [stdout-stat : (__tl_dyn-array u8)
          (__tl_make-array u8 fs-linux-stat-buffer-size)]
        (and
          (=
            (unsafe
              (linux-syscall-newfstatat
                fs-linux-at-fdcwd
                (io.array-const-ptr path-bytes)
                (io.array-ptr path-stat)
                0))
            0)
          (=
            (unsafe
              (linux-syscall-newfstatat
                1
                (io.array-const-ptr empty-path)
                (io.array-ptr stdout-stat)
                fs-linux-at-empty-path))
            0)
          (=
            (metadata-read-i64-from (& path-stat) fs-linux-stat-device-offset)
            (metadata-read-i64-from (& stdout-stat) fs-linux-stat-device-offset))
          (=
            (metadata-read-i64-from (& path-stat) fs-linux-stat-inode-offset)
            (metadata-read-i64-from (& stdout-stat) fs-linux-stat-inode-offset)))))))

;: Preserve the former metadata runtime's raw fallback when Windows gives no code.
(cfg
  windows
  (define (fs-windows-metadata-error-status) : i64
    (let
      [status : i64 (fs-windows-last-error-status)]
      (if (= status io.io-status-ok)
        1
        status))))

(cfg
  windows
  (define (fs-windows-file-kind-from-attributes
    [attrs : i64]
    [no-follow : bool]) : i64
    (if (and
      no-follow
      (not (= (bit-and attrs fs-windows-file-attribute-reparse-point) 0)))
      fs-file-kind-other-code
      (if (not (= (bit-and attrs fs-windows-file-attribute-directory) 0))
        fs-file-kind-directory-code
        fs-file-kind-regular-code))))

(cfg
  windows
  (unsafe
    (define (fs-windows-file-size-from-data [data : (MutPtr u8)]) : i64
      (let
        [high : u64
          (cast
            (unsafe
              (metadata-read-u32-at data fs-windows-file-size-high-offset))
            : u64)]
        [low : u64
          (cast
            (unsafe
              (metadata-read-u32-at data fs-windows-file-size-low-offset))
            : u64)]
        (cast (bit-or low (shl high 32)) : i64)))))

(cfg
  windows
  (unsafe
    (define (fs-windows-file-metadata-probe
      [path : (Ptr u8)]
      [no-follow : bool]) : FsFileMetadataProbe
      (let
        [data : (__tl_dyn-array u8)
          (__tl_make-array u8 fs-windows-file-attribute-data-size)]
        [dataptr : (MutPtr u8) (io.array-ptr data)]
        [wide : (__tl_dyn-array u16)
          (unsafe
            (io.windows-extended-path path))]
        [ok : i32
          (if (= (array-length wide) 0)
            (cast 0 : i32)
            (unsafe
              (fs-win-get-file-attributes-ex
                (unsafe
                  (ptr-cast (__tl_array-data wide) : (Ptr u16)))
                (cast 0 : i32)
                dataptr)))]
        (if (= ok (cast 0 : i32))
          (let
            [status : i64 (fs-windows-metadata-error-status)]
            (FsFileMetadataProbe status status 0 0))
          (let
            [kind : i64
              (fs-windows-file-kind-from-attributes
                (cast
                  (metadata-read-u32-from
                    (& data)
                    fs-windows-file-attributes-offset)
                  : i64)
                no-follow)]
            [high : u64
              (cast
                (metadata-read-u32-from
                  (& data)
                  fs-windows-file-size-high-offset)
                : u64)]
            [low : u64
              (cast
                (metadata-read-u32-from
                  (& data)
                  fs-windows-file-size-low-offset)
                : u64)]
            (FsFileMetadataProbe
              io.io-status-ok
              kind
              (if (= kind fs-file-kind-regular-code)
                (cast (bit-or low (shl high 32)) : i64)
                0)
              0)))))))

;: Identity of a filesystem object, including the device or volume that owns it.
(defstruct FsFileIdentity
  (device u64)
  (file u64))

;: Filesystem identity on success or the host error for the requested path.
(defenum ResultFsFileIdentity
  (OkFsFileIdentity FsFileIdentity)
  (ErrFsFileIdentity io.IoError))

(cfg
  windows
  (unsafe
    (define (file-identity-from-path [ptr : (Ptr u8)] [path : (& str)]) : ResultFsFileIdentity
      (unsafe
        (let
          ;; FILE_FLAG_BACKUP_SEMANTICS permits a metadata-only directory open.
          [handle : i64 (io.windows-create-file ptr 0 7 0 3 0x02000000 0)]
          (when
            (= handle -1)
            (return
              (ErrFsFileIdentity
                (io.error-from-status path (fs-windows-last-error-status)))))
          (let
            ;; BY_HANDLE_FILE_INFORMATION: volume serial at 28, file index at 44.
            [data : (__tl_dyn-array u8) (__tl_make-array u8 52)]
            [ok : i32 (fs-win-get-file-information handle (io.array-ptr data))]
            [status : i64
              (if (= ok 0)
                (fs-windows-last-error-status)
                0)]
            [closed : i32 (fs-win-close-handle handle)]
            (cond
              [(= ok 0) (ErrFsFileIdentity (io.error-from-status path status))]
              [(= closed 0)
                (ErrFsFileIdentity
                  (io.error-from-status path (fs-windows-last-error-status)))]
              [else
                (OkFsFileIdentity
                  (FsFileIdentity
                    (cast (metadata-read-u32-from (& data) 28) : u64)
                    (bit-or
                      (shl (cast (metadata-read-u32-from (& data) 44) : u64) 32)
                      (cast (metadata-read-u32-from (& data) 48) : u64))))])))))))

(cfg
  (not windows)
  (unsafe
    (define (file-identity-from-path [ptr : (Ptr u8)] [path : (& str)]) : ResultFsFileIdentity
      (unsafe
        (let
          [data : (__tl_dyn-array u8)
            (__tl_make-array u8 fs-linux-stat-buffer-size)]
          [status : i64
            (status-from-result
              (linux-syscall-newfstatat
                fs-linux-at-fdcwd
                ptr
                (io.array-ptr data)
                0))]
          (if (= status 0)
            (OkFsFileIdentity
              (FsFileIdentity
                (cast
                  (metadata-read-i64-from (& data) fs-linux-stat-device-offset)
                  : u64)
                (cast
                  (metadata-read-i64-from (& data) fs-linux-stat-inode-offset)
                  : u64)))
            (ErrFsFileIdentity (io.error-from-status path status))))))))

;: Identify a filesystem object through any path that resolves to it.
(define (file-identity [path : (& str)]) : ResultFsFileIdentity
  (unsafe
    (let
      [bytes : (__tl_dyn-array u8) (io.c-string path)]
      (file-identity-from-path (io.array-const-ptr bytes) path))))

;: Probe path metadata and return status, kind sentinel, and regular-file size.
(define (file-metadata-probe-with-links
  [path : (& path str)]
  [no-follow : bool]) : FsFileMetadataProbe
  (let
    [path-bytes : (__tl_dyn-array u8) (io.c-string path)]
    [path-ptr : (Ptr u8) (io.array-const-ptr path-bytes)]
    (cfg
      windows
      (unsafe
        (fs-windows-file-metadata-probe path-ptr no-follow))
      (unsafe
        (linux-file-metadata-probe path-ptr no-follow)))))

;: Probe path metadata while following symbolic links.
(define (file-metadata-probe [path : (& path str)]) : FsFileMetadataProbe
  (file-metadata-probe-with-links path false))

;: Return the host status code or sentinel for a filesystem node kind.
(define (file-kind-status [path : (& path str)]) : i64
  (__tl-project-field (file-metadata-probe path) kind))

;: Return the host status code or kind without following symbolic links.
;:
;: Symbolic links and Windows reparse points are reported as "other".
(define (file-kind-status-no-follow [path : (& path str)]) : i64
  (__tl-project-field (file-metadata-probe-with-links path true) kind))

;: Return the host status code for retrieving a regular-file size.
(define (file-size-status [path : (& path str)]) : i64
  (__tl-project-field (file-metadata-probe path) status))

;: Return the host-reported byte size for a regular file.
(define (file-size [path : (& path str)]) : i64
  (__tl-project-field (file-metadata-probe path) size))

;: Linux `ERANGE` status returned when the current-dir buffer is too small.
(define fs-status-range : i64
  34)

;: Initial current-directory FFI buffer size including the trailing NUL.
(define fs-current-dir-initial-capacity : i64
  256)

;: Maximum current-directory buffer size attempted by the bounded grow loop.
(define fs-current-dir-max-capacity : i64
  32768)

;: Grow the current-directory buffer, honoring an explicit platform request.
(define (current-dir-next-capacity [capacity : i64] [requested : i64]) : i64
  (if (> requested capacity)
    requested
    (* capacity 2)))

;: Probe the current directory with a platform-specific bounded grow loop.
(define (current-dir-status-loop [capacity : i64]) : i64
  (cfg
    windows
    (if (> capacity stdlib.fs.fs-current-dir-max-capacity)
      io.io-status-name-too-long
      (let
        [buf : (__tl_dyn-array u8) (__tl_make-array u8 capacity)]
        [written : i64
          (cast
            (unsafe
              (stdlib.fs.fs-windows-get-current-directory
                (cast capacity : u32)
                (io.array-ptr buf)))
            : i64)]
        (if (= written 0)
          io.io-status-io-error
          (if (< written capacity)
            io.io-status-ok
            (stdlib.fs.current-dir-status-loop
              (stdlib.fs.current-dir-next-capacity capacity written))))))
    (if (> capacity stdlib.fs.fs-current-dir-max-capacity)
      io.io-status-name-too-long
      (let
        [buf : (__tl_dyn-array u8) (__tl_make-array u8 capacity)]
        [result : (Ptr u8)
          (unsafe
            (stdlib.fs.linux-syscall-getcwd (io.array-ptr buf) capacity))]
        (if (ptr-null? result)
          (let
            [status : i64 (io.last-error-code)]
            (if (= status stdlib.fs.fs-status-range)
              (if (< capacity stdlib.fs.fs-current-dir-max-capacity)
                (stdlib.fs.current-dir-status-loop (* capacity 2))
                io.io-status-name-too-long)
              status))
          io.io-status-ok)))))

;: Read the current directory into an owned String.
(define (current-dir-loop [capacity : i64]) : String
  (cfg
    windows
    (if (> capacity stdlib.fs.fs-current-dir-max-capacity)
      ""
      (let
        [buf : (__tl_dyn-array u8) (__tl_make-array u8 capacity)]
        [written : i64
          (cast
            (unsafe
              (stdlib.fs.fs-windows-get-current-directory
                (cast capacity : u32)
                (io.array-ptr buf)))
            : i64)]
        (if (= written 0)
          ""
          (if (< written capacity)
            (unsafe
              (io.copy-c-string (io.array-const-ptr buf)))
            (stdlib.fs.current-dir-loop
              (stdlib.fs.current-dir-next-capacity capacity written))))))
    (if (> capacity stdlib.fs.fs-current-dir-max-capacity)
      ""
      (let
        [buf : (__tl_dyn-array u8) (__tl_make-array u8 capacity)]
        [result : (Ptr u8)
          (unsafe
            (stdlib.fs.linux-syscall-getcwd (io.array-ptr buf) capacity))]
        (if (ptr-null? result)
          (let
            [status : i64 (io.last-error-code)]
            (if (= status stdlib.fs.fs-status-range)
              (if (< capacity stdlib.fs.fs-current-dir-max-capacity)
                (stdlib.fs.current-dir-loop (* capacity 2))
                "")
              ""))
          (unsafe
            (io.copy-c-string result)))))))

;: Return the host status code for retrieving the current working directory.
(define (current-dir-status) : i64
  (stdlib.fs.current-dir-status-loop stdlib.fs.fs-current-dir-initial-capacity))

;: Return the process current directory as an owned String.
(define (current-dir) : String
  (stdlib.fs.current-dir-loop stdlib.fs.fs-current-dir-initial-capacity))

;: Common host status code for attempting to create an already-existing path.
(define fs-status-already-exists : i64
  17)

;: Maximum supported nesting beneath the stage root, measured in directory edges.
(define owned-tree-max-depth : i64
  256)

;: Maximum collision retries for `try-create-temp-dir`.
(define fs-temp-attempt-limit : i64
  100)

;: Portable coarse filesystem node kind.
(defenum FsFileKind
  (FsFileRegular)
  (FsFileDirectory)
  (FsFileOther))

;: Minimal filesystem metadata. `size` is the byte length for regular files.
(defstruct FsMetadata
  (kind FsFileKind)
  (size i64))

;: Host handle for a crash-released advisory file lock.
(defstruct FsFileLock
  (handle i64 (:opaque)))

;: Result of acquiring an advisory file lock.
(defenum ResultFsFileLock
  (OkFsFileLock FsFileLock)
  (ErrFsFileLock io.IoError))

;: Result type for file-kind probes.
(defenum ResultFsFileKind
  (OkFsFileKind FsFileKind)
  (ErrFsFileKind io.IoError))

;: Result type for filesystem metadata probes.
(defenum ResultFsMetadata
  (OkFsMetadata FsMetadata)
  (ErrFsMetadata io.IoError))

;: Return true on Windows-style hosts.
(define (windows?) : bool
  (string.eq (env.path-list-separator) ";"))

;: Return the preferred path separator for the current host.
(define (path-separator) : String
  (if (stdlib.fs.windows?)
    "\\"
    "/"))

;: Return the preferred path separator as a character.
(define (path-separator-char) : char
  (if (stdlib.fs.windows?)
    '\\'
    '/'))

;: Return true when `c` is either Unix or Windows path separator syntax.
(define (path-separator? [c : char]) : bool
  (if (string.char-eq c '/')
    true
    (string.char-eq c '\\')))

;: Return true when `path` starts with either supported separator character.
(define (path-starts-separator? [path : (& path str)]) : bool
  (if (> (string-length path) 0)
    (stdlib.fs.path-separator? (string-ref path 0))
    false))

;: Return true when `path` ends with either supported separator character.
(define (path-ends-separator? [path : (& path str)]) : bool
  (let
    [n : i64 (string-length path)]
    (if (> n 0)
      (stdlib.fs.path-separator? (string-ref path (- n 1)))
      false)))

;: Return true when `path` starts with a Windows drive designator like `C:`.
;:
;: `C:relative` is drive-qualified but not absolute. `path-safe-relative?`
;: rejects drive-qualified strings because they are not portable root suffixes.
(define (path-drive-qualified? [path : (& path str)]) : bool
  (if (> (string-length path) 1)
    (string.char-eq (string-ref path 1) ':')
    false))

;: Return true when `path` is rooted or drive-absolute.
;:
;: Both `/` and `\` count as rooted separators. Windows drive-style absolute
;: paths require a separator after the drive designator, such as `C:/tmp` or
;: `C:\tmp`; drive-relative strings like `C:tmp` return false.
(define (path-absolute? [path : (& path str)]) : bool
  (let
    [n : i64 (string-length path)]
    (cond
      [(= n 0) false]
      [(stdlib.fs.path-separator? (string-ref path 0)) true]
      [(> n 2)
        (and
          (stdlib.fs.path-drive-qualified? path)
          (stdlib.fs.path-separator? (string-ref path 2)))]
      [else false])))

;: Render normalized path segments using `/` separators.
(define (path-segment-vec-render-from
  [segments : (& segments svec.Vec)]
  [index : i64]
  [prefix : String]) : String
  (if (>= index (svec.len segments))
    prefix
    (let
      [segment : String (svec.get segments index "")]
      [next-prefix : String
        (if (= (string-length prefix) 0)
          segment
          (str_cat.str-cat prefix "/" segment))]
      (stdlib.fs.path-segment-vec-render-from segments (+ index 1) next-prefix))))

;: Render normalized path segments using `/` separators.
(define (path-segment-vec-render [segments : svec.Vec]) : String
  (stdlib.fs.path-segment-vec-render-from (& segments) 0 ""))

;: Fold one lexical path segment into the normalized segment stack.
(define (path-normalize-segment
  [segment : String]
  [segments : (&mut segments svec.Vec)]
  [rooted : bool]) : unit
  (cond
    [(string.eq segment "") unit]
    [(string.eq segment ".") unit]
    [(not (string.eq segment "..")) (svec.push-ref! segments segment)]
    [(<= (svec.len segments) 0)
      (if rooted
        unit
        (svec.push-ref! segments segment))]
    [else
      (let
        [top : String (svec.last segments "")]
        (if (string.eq top "..")
          (begin
            (svec.push-ref! segments segment)
            unit)
          (begin
            (match (svec.pop-ref! segments)
              [(Ok _) unit]
              [Empty unit])
            unit)))]))

;: Return the end of the server/share anchor, or zero for a non-UNC path.
(define (path-unc-anchor-end [path : (& path str)]) : i64
  (let
    [n : i64 (string-length path)]
    [i : i64 2]
    [part : i64 0]
    (unless
      (and
        (> n 4)
        (stdlib.fs.path-separator? (string-ref path 0))
        (stdlib.fs.path-separator? (string-ref path 1)))
      (return 0))
    (while (< part 2)
      (let
        [start : i64 i]
        (while (and
          (< i n)
          (not (stdlib.fs.path-separator? (string-ref path i))))
          (+= i 1))
        (let
          [segment : String (string.substring path start (- i start))]
          (when
            (or
              (string.eq segment "")
              (string.eq segment ".")
              (string.eq segment ".."))
            (return 0)))
        (when (= part 0) (+= i 1)))
      (+= part 1))
    i))

;: Lexically normalize `path` without resolving symlinks or touching the host FS.
;:
;: Both `/` and `\` are accepted as separators. Repeated separators and `.`
;: segments are removed, `..` pops a normal segment, rooted paths stay rooted,
;: and leading `..` segments are preserved for relative paths. UNC paths keep
;: their `//server/share` anchor. Normalized output
;: uses `/` as its stable separator on every host; empty relative paths normalize
;: to `"."`.
(define (path-normalize [path : (& path str)]) : String
  (let
    [n : i64 (string-length path)]
    [drive-root : bool
      (if (> n 2)
        (if (stdlib.fs.path-drive-qualified? path)
          (stdlib.fs.path-separator? (string-ref path 2))
          false)
        false)]
    [unc-end : i64 (stdlib.fs.path-unc-anchor-end path)]
    [rooted : bool
      (if drive-root
        true
        (if (> n 0)
          (stdlib.fs.path-separator? (string-ref path 0))
          false))]
    [i : i64 (cond [(> unc-end 0) unc-end] [drive-root 3] [rooted 1] [else 0])]
    [segment-start : i64 i]
    [segments : svec.Vec (svec.new)]
    (while (< i n)
      (if (stdlib.fs.path-separator? (string-ref path i))
        (begin
          (stdlib.fs.path-normalize-segment
            (string.substring path segment-start (- i segment-start))
            (&mut segments)
            rooted)
          (set! segment-start (+ i 1)))
        (set! segment-start segment-start))
      (set! i (+ i 1)))
    (stdlib.fs.path-normalize-segment
      (string.substring path segment-start (- n segment-start))
      (&mut segments)
      rooted)
    (let
      [body : String (stdlib.fs.path-segment-vec-render segments)]
      (cond
        [(> unc-end 0)
          (let
            [split : i64 2]
            (while (not (stdlib.fs.path-separator? (string-ref path split)))
              (+= split 1))
            (let
              [anchor : String
                (str_cat.str-cat
                  "//"
                  (string.substring path 2 (- split 2))
                  "/"
                  (string.substring path (+ split 1) (- unc-end (+ split 1))))]
              (if (string.eq body "")
                anchor
                (str_cat.str-cat anchor "/" body))))]
        [(if drive-root
            (= (string-length body) 0)
            false)
          (str_cat.str-cat (string.substring path 0 2) "/")]
        [drive-root (str_cat.str-cat (string.substring path 0 2) "/" body)]
        [(if rooted
            (= (string-length body) 0)
            false)
          "/"]
        [rooted (str_cat.str-cat "/" body)]
        [(= (string-length body) 0) "."]
        [else body]))))

;: Return true when a normalized relative path still escapes via leading `..`.
(define (path-normalized-escapes? [normalized : (& normalized str)]) : bool
  (let
    [n : i64 (string-length normalized)]
    [parent : String ".."]
    (or
      (string.eq normalized (& parent))
      (and
        (> n 2)
        (string.char-eq (string-ref normalized 0) '.')
        (string.char-eq (string-ref normalized 1) '.')
        (stdlib.fs.path-separator? (string-ref normalized 2))))))

;: Return true when `path` is a non-empty relative suffix that stays below root.
;:
;: This is a lexical guard to use before joining user-controlled suffixes under
;: a trusted root. It rejects empty/`.` paths, absolute or drive-qualified paths,
;: and normalized paths whose first segment is `..`. It does not canonicalize
;: symlinks or query the filesystem.
(define (path-safe-relative? [path : (& path str)]) : bool
  (if (stdlib.fs.path-absolute? path)
    false
    (if (stdlib.fs.path-drive-qualified? path)
      false
      (let
        [normalized : String (stdlib.fs.path-normalize path)]
        (if (not (string.eq normalized "."))
          (not (stdlib.fs.path-normalized-escapes? (& normalized)))
          false)))))

;: Join `left` and `right` with exactly one host path separator when needed.
;:
;: Empty sides are returned without allocating an extra separator.
(define (path-join [left : (& left str)] [right : (& right str)]) : String
  (cond
    [(= (string-length left) 0) (string.copy right)]
    [(= (string-length right) 0) (string.copy left)]
    [(stdlib.fs.path-separator? (string-ref left (- (string-length left) 1)))
      (if (stdlib.fs.path-separator? (string-ref right 0))
        (let
          [trimmed-right : String
            (string.substring right 1 (- (string-length right) 1))]
          (str_cat.str-cat left trimmed-right))
        (str_cat.str-cat left right))]
    [(stdlib.fs.path-separator? (string-ref right 0))
      (str_cat.str-cat left right)]
    [else
      (let
        [separator : String (stdlib.fs.path-separator)]
        [left-with-separator : String (str_cat.str-cat left separator)]
        (str_cat.str-cat left-with-separator right))]))

;: Join two owned `String` path segments by delegating to `path-join`.
;:
;: This helper is the fixed-arity expansion target for `path-join-many`;
;: call `path-join` directly when the caller already has borrowed text.
(define (path-join-owned-pair [left : String] [right : String]) : String
  (stdlib.fs.path-join (& left) (& right)))

;: Join zero or more owned `String` path segments by chaining pairwise joins.
;:
;: This macro is the variadic public spelling because `path-join` remains the
;: two-argument borrowed function. With no segments it expands to `""`; with one
;: segment it expands to that segment unchanged.
(defmacro (path-join-many [segments : String ...]) : String
  (if (= (comptime.expr-list-length segments) 0)
    `""
    `(path-join-fold
      (__path-join-segments ,@segments)
      ,(comptime.expr-list-nth segments 0)
      1)))

;: Internal left-fold step for `path-join-many`: read segments by index
;: (`expr-list-nth`) from the carrier and thread the joined accumulator, instead
;: of peeling a shrinking tail. `acc` is the path built so far and `idx` is the
;: next segment position.
(defmacro (path-join-fold
  [carrier : comptime.Expr]
  [acc : String]
  [idx : comptime.Expr]) : String
  (match idx
    [(comptime.Expr.Int i)
      (match carrier
        [(comptime.Expr.Call _ elems)
          (if (>= i (comptime.expr-list-length elems))
            acc
            `(path-join-fold
              ,carrier
              (path-join-owned-pair ,acc ,(comptime.expr-list-nth elems i))
              ,(comptime.expr-int (+ i 1))))]
        [_ acc])]
    [_ acc]))

;: Index of the last path separator in `path`, or `-1` when there is none.
(define (last-separator-index [path : (& path str)]) : i64
  (let
    [n : i64 (string-length path)]
    [i : i64 0]
    [last : i64 -1]
    (while (< i n)
      (if (stdlib.fs.path-separator? (string-ref path i))
        (set! last i)
        (set! last last))
      (set! i (+ i 1)))
    last))

;: Directory portion of `path`, without a trailing separator.
;:
;: Returns `"."` when `path` has no separator, and the host separator when the
;: only separator is the leading one (a root child such as `/main.tl`).
(define (dirname [path : (& path str)]) : String
  (let
    [last : i64 (last-separator-index path)]
    (if (< last 0)
      "."
      (if (= last 0)
        (stdlib.fs.path-separator)
        (string.substring path 0 last)))))

;: Final component of `path` (the part after the last separator).
;:
;: Returns `path` unchanged when there is no separator, and `""` when `path`
;: ends with a separator.
(define (basename [path : (& path str)]) : String
  (let
    [n : i64 (string-length path)]
    [last : i64 (last-separator-index path)]
    (if (< last 0)
      (string.copy path)
      (string.substring path (+ last 1) (- n (+ last 1))))))

;: Extension of `path` without the leading dot (e.g. `"tl"` for `main.tl`).
;:
;: Operates on the basename, so directory dots do not count. Returns `""` when
;: the basename has no dot or is a dotfile (a leading-dot name like
;: `.gitignore`, which has no extension).
(define (extension [path : (& path str)]) : String
  (let
    [base : String (basename path)]
    [bn : i64 (string-length base)]
    [i : i64 0]
    [dot : i64 -1]
    (while (< i bn)
      (if (string.char-eq (string-ref base i) '.')
        (set! dot i)
        (set! dot dot))
      (set! i (+ i 1)))
    (if (<= dot 0)
      ""
      (string.substring base (+ dot 1) (- bn (+ dot 1))))))

;: Convert a runtime file-kind status into a structured result.
(define (file-kind-status-result [path : (& path str)] [status : i64]) : ResultFsFileKind
  (cond
    [(= status stdlib.fs.fs-file-kind-regular-code)
      (OkFsFileKind (FsFileRegular))]
    [(= status stdlib.fs.fs-file-kind-directory-code)
      (OkFsFileKind (FsFileDirectory))]
    [(= status stdlib.fs.fs-file-kind-other-code) (OkFsFileKind (FsFileOther))]
    [else (ErrFsFileKind (io.error-from-status path status))]))

;: Create `path` as a directory, returning a structured status.
;:
;: Linux uses mode `0700`; Windows calls kernel32 `CreateDirectoryW`.
(define (try-mkdir [path : (& path str)]) : io.ResultIoUnit
  (let
    [path-text : String (string.copy path)]
    (if (io.empty-path? path)
      (ErrIoUnit (io.invalid-path-error path))
      (let
        [status-path : String (string.copy (& path-text))]
        [status : i64 (stdlib.fs.mkdir-status-owned status-path)]
        [error : io.IoError (io.error-from-owned-status path-text status)]
        (if (= status io.io-status-ok)
          OkIoUnit
          (ErrIoUnit error))))))

;: Create `path` as a directory when it is missing.
;:
;: A pre-existing path reported by the host as already-created is accepted.
(define (try-mkdir-if-missing [path : (& path str)]) : io.ResultIoUnit
  (let
    [path-text : String (string.copy path)]
    (if (io.empty-path? path)
      (ErrIoUnit (io.invalid-path-error path))
      (let
        [status-path : String (string.copy (& path-text))]
        [status : i64 (stdlib.fs.mkdir-status-owned status-path)]
        [error : io.IoError (io.error-from-owned-status path-text status)]
        (if (or
          (= status io.io-status-ok)
          (= status stdlib.fs.fs-status-already-exists))
          OkIoUnit
          (ErrIoUnit error))))))

;: Remove a file path, returning a structured status.
(define (try-remove-file [path : (& path str)]) : io.ResultIoUnit
  (let
    [path-text : String (string.copy path)]
    (if (io.empty-path? path)
      (ErrIoUnit (io.invalid-path-error path))
      (let
        [status-path : String (string.copy (& path-text))]
        [status : i64 (stdlib.fs.remove-file-status-owned status-path)]
        [error : io.IoError (io.error-from-owned-status path-text status)]
        (if (= status io.io-status-ok)
          OkIoUnit
          (ErrIoUnit error))))))

;: Delete a Windows file entry even when its read-only attribute is set.
;: Other hard links retain their attributes, and reparse points are not followed.
(cfg
  windows
  (define (try-remove-read-only-file [path : (& str)]) : io.ResultIoUnit
    (if (io.empty-path? path)
      (ErrIoUnit (io.invalid-path-error path))
      (let
        [path-bytes : (__tl_dyn-array u8) (io.c-string path)]
        [flags : (__tl_dyn-array u32) (__tl_make-array u32 1)]
        ;; DELETE | POSIX_SEMANTICS | IGNORE_READONLY_ATTRIBUTE.
        (set! (array-ref flags 0) (cast 0x13 : u32))
        (let
          ;; DELETE access, share all, OPEN_EXISTING, OPEN_REPARSE_POINT.
          [handle : i64
            (unsafe
              (io.windows-create-file
                (io.array-const-ptr path-bytes)
                0x10000
                7
                0
                3
                0x200000
                0))]
          (when
            (= handle -1)
            (return
              (ErrIoUnit
                (io.error-from-status
                  path
                  (fs-windows-nonzero-status (fs-windows-last-error-status))))))
          (let
            [status : i64
              (unsafe
                (if (=
                  (fs-win-set-file-information
                    handle
                    21
                    (ptr-cast (__tl_array-data flags) : (Ptr u8))
                    4)
                  0)
                  (fs-windows-nonzero-status (fs-windows-last-error-status))
                  io.io-status-ok))]
            [closed : i32
              (unsafe
                (fs-win-close-handle handle))]
            (cond
              [(not (= status io.io-status-ok))
                (ErrIoUnit (io.error-from-status path status))]
              [(= closed 0)
                (ErrIoUnit
                  (io.error-from-status
                    path
                    (fs-windows-nonzero-status (fs-windows-last-error-status))))]
              [else OkIoUnit])))))))

;: Remove an empty directory path, returning a structured status.
(define (try-remove-dir [path : (& path str)]) : io.ResultIoUnit
  (let
    [path-text : String (string.copy path)]
    (if (io.empty-path? path)
      (ErrIoUnit (io.invalid-path-error path))
      (let
        [status-path : String (string.copy (& path-text))]
        [status : i64 (stdlib.fs.remove-dir-status-owned status-path)]
        [error : io.IoError (io.error-from-owned-status path-text status)]
        (if (= status io.io-status-ok)
          OkIoUnit
          (ErrIoUnit error))))))

;: Rename `source` to `destination`, returning a structured status.
;:
;: Host replacement behavior is target-defined: Linux follows `rename(2)`;
;: Windows uses MoveFileExW with replacement enabled.
(define (try-rename
  [source : (& source str)]
  [destination : (& destination str)]) : io.ResultIoUnit
  (if (= (string-length source) 0)
    (ErrIoUnit (IoInvalidPath (string.copy source)))
    (if (= (string-length destination) 0)
      (ErrIoUnit (IoInvalidPath (string.copy destination)))
      (let
        [source-text : String (string.copy source)]
        [destination-text : String (string.copy destination)]
        [arrow : String " -> "]
        [source-arrow : String (str_cat.str-cat source arrow)]
        [path : String (str_cat.str-cat source-arrow destination)]
        [status : i64
          (stdlib.fs.rename-status-owned source-text destination-text)]
        (if (= status io.io-status-ok)
          OkIoUnit
          (ErrIoUnit (io.error-from-owned-status path status)))))))

;: Atomically replace `destination` with the sibling file at `source`.
;:
;: Linux uses `rename(2)`. Windows uses FileRenameInfoEx with POSIX semantics
;: so readers sharing delete keep their old bytes and new opens see the
;: replacement. Paths use the active Windows file-API codepage and become
;: extended-length wide paths. An unsupported information class (error 87)
;: falls back to MoveFileExW, which can fail if the destination is open.
;: Callers are responsible for flushing file data. Atomic visibility does not
;: imply power-loss durability of the directory entry.
(define (try-atomic-replace
  [source : (& source str)]
  [destination : (& destination str)]) : io.ResultIoUnit
  (if (= (string-length source) 0)
    (ErrIoUnit (IoInvalidPath (string.copy source)))
    (if (= (string-length destination) 0)
      (ErrIoUnit (IoInvalidPath (string.copy destination)))
      (let
        [source-text : String (string.copy source)]
        [destination-text : String (string.copy destination)]
        [arrow : String " -> "]
        [source-arrow : String (str_cat.str-cat source arrow)]
        [path : String (str_cat.str-cat source-arrow destination)]
        [status : i64
          (stdlib.fs.atomic-replace-status-owned source-text destination-text)]
        (cond
          [(= status io.io-status-ok) OkIoUnit]
          [(< status 0)
            (ErrIoUnit
              (IoSystemCode
                io.io-status-io-error
                (str_cat.str-cat
                  "close after atomic replacement (Windows error "
                  (string.int->string (- 0 status))
                  "): "
                  path)))]
          [else (ErrIoUnit (io.error-from-owned-status path status))])))))

;: Acquire a blocking cross-process advisory lock on `path`.
;:
;: The lock is released by `file-lock-release` or automatically by the host if
;: the process terminates. Callers should keep a stable coordination path; the
;: file may remain after release and must not be unlinked while users can race.
(define (file-lock-acquire [path : (& path str)]) : ResultFsFileLock
  (let
    [path-text : String (string.copy path)]
    (if (io.empty-path? path)
      (ErrFsFileLock (io.invalid-path-error path))
      (let
        [handle : i64
          (unsafe
            (stdlib.fs.file-lock-open-owned path-text))]
        (if (< handle 0)
          (ErrFsFileLock (io.error-from-status path (- 0 handle)))
          (OkFsFileLock (FsFileLock handle)))))))

;: Acquire a blocking shared lock that excludes `file-lock-try-acquire`.
;:
;: On Linux, children spawned while it is held inherit it and keep it after
;: this process exits. Release it only by exit or `file-lock-release`.
(define (file-lock-acquire-shared [path : (& path str)]) : ResultFsFileLock
  (match (file-lock-try-acquire-mode path 0)
    [(LockedFsFileTryLock lock) (OkFsFileLock lock)]
    [(BusyFsFileTryLock) (ErrFsFileLock (io.invalid-path-error path))]
    [(ErrFsFileTryLock error) (ErrFsFileLock error)]))

;: Result of a non-blocking exclusive lock attempt.
(defenum ResultFsFileTryLock
  (LockedFsFileTryLock FsFileLock)
  (BusyFsFileTryLock)
  (ErrFsFileTryLock io.IoError))

;: Take an exclusive lock only if no shared or exclusive holder exists.
(define (file-lock-try-acquire [path : (& path str)]) : ResultFsFileTryLock
  (file-lock-try-acquire-mode path 1))

;: Lock `path` in a `file-lock-open-mode` mode; only mode 1 can report busy.
(define (file-lock-try-acquire-mode [path : (& path str)] [mode : i64]) : ResultFsFileTryLock
  (if (io.empty-path? path)
    (ErrFsFileTryLock (io.invalid-path-error path))
    (let
      [handle : i64
        (unsafe
          (stdlib.fs.file-lock-open-mode (string.copy path) mode))]
      (cond
        [(= handle file-lock-busy-status) BusyFsFileTryLock]
        [(< handle 0)
          (ErrFsFileTryLock (io.error-from-status path (- 0 handle)))]
        [else (LockedFsFileTryLock (FsFileLock handle))]))))

;: Release a file lock acquired by `file-lock-acquire`.
(define (file-lock-release [lock : FsFileLock]) : io.ResultIoUnit
  (let
    [status : i64
      (unsafe
        (stdlib.fs.file-lock-close-status lock.handle))]
    (if (= status io.io-status-ok)
      OkIoUnit
      (ErrIoUnit (io.error-from-label "file-lock-release" status)))))

;: Check a regular file's size and, where representable, its Git executable bit.
;: Missing paths, symlinks and reparse points return false. Other probe errors propagate.
(define (try-regular-file-matches?
  [path : (& str)]
  [size : i64]
  [_executable : bool]) : io.ResultIoBool
  (let
    [probe : FsFileMetadataProbe (file-metadata-probe-with-links path true)]
    (cond
      [(io.status-expected-absence? probe.status) (OkIoBool false)]
      [(!= probe.status io.io-status-ok)
        (ErrIoBool (io.error-from-status path probe.status))]
      [else
        (OkIoBool
          (and
            (= probe.kind fs-file-kind-regular-code)
            (= probe.size size)
            (cfg windows true (= (!= (bit-and probe.mode 64) 0) _executable))))])))

;: Return true when a regular file matches the requested size and executable bit.
;: An unavailable file returns false. Windows ignores the executable bit.
(define (regular-file-matches?
  [path : (& str)]
  [size : i64]
  [executable : bool]) : bool
  (match (try-regular-file-matches? path size executable)
    [(OkIoBool matches) matches]
    [(ErrIoBool _) false]))

;: Probe the coarse filesystem kind of `path`.
;:
;: Linux and Windows report regular files, directories, and other node kinds.
(define (try-file-kind [path : (& path str)]) : ResultFsFileKind
  (let
    [path-text : String (string.copy path)]
    (if (io.empty-path? path)
      (ErrFsFileKind (io.invalid-path-error path))
      (stdlib.fs.file-kind-status-result
        path
        (stdlib.fs.file-kind-status path-text)))))

;: Probe the coarse filesystem kind of `path` without following symbolic links.
;:
;: Symbolic links and Windows reparse points are returned as `FsFileOther`.
(define (try-file-kind-no-follow [path : (& path str)]) : ResultFsFileKind
  (let
    [path-text : String (string.copy path)]
    (if (io.empty-path? path)
      (ErrFsFileKind (io.invalid-path-error path))
      (stdlib.fs.file-kind-status-result
        path
        (stdlib.fs.file-kind-status-no-follow path-text)))))

;: Return true when `kind` is `FsFileRegular`.
(define (file-kind-regular? [kind : FsFileKind]) : bool
  (match kind
    [(FsFileRegular) true]
    [_ false]))

;: Return true when `kind` is `FsFileDirectory`.
(define (file-kind-directory? [kind : FsFileKind]) : bool
  (match kind
    [(FsFileDirectory) true]
    [_ false]))

;: Return true when `kind` is `FsFileOther`.
(define (file-kind-other? [kind : FsFileKind]) : bool
  (match kind
    [(FsFileOther) true]
    [_ false]))

;: Return the node kind stored in `metadata`.
(define (metadata-kind [metadata : FsMetadata]) : FsFileKind
  metadata.kind)

;: Return the regular-file byte size stored in `metadata`.
(define (metadata-size [metadata : FsMetadata]) : i64
  metadata.size)

;: Probe the node kind and regular-file size together without following links.
;:
;: Symbolic links and Windows reparse points have kind `FsFileOther` and size zero.
(define (try-file-metadata-no-follow [path : (& str)]) : ResultFsMetadata
  (if (io.empty-path? path)
    (ErrFsMetadata (io.invalid-path-error path))
    (let
      [probe : FsFileMetadataProbe
        (stdlib.fs.file-metadata-probe-with-links path true)]
      [kind (try (stdlib.fs.file-kind-status-result path probe.kind))]
      (OkFsMetadata (FsMetadata kind probe.size)))))

;: Probe minimal metadata for `path`.
;:
;: Linux and Windows report the coarse kind and, for regular files, byte size
;: through the runtime metadata helper. Directory and other node sizes are
;: reported as zero.
(define (try-file-metadata [path : (& path str)]) : ResultFsMetadata
  (let
    [path-text : String (string.copy path)]
    (if (io.empty-path? path)
      (ErrFsMetadata (io.invalid-path-error path))
      (let
        [kind (try (stdlib.fs.try-file-kind path))]
        (if (stdlib.fs.file-kind-regular? kind)
          (let
            [status : i64 (stdlib.fs.file-size-status (string.copy path-text))]
            (if (= status io.io-status-ok)
              (OkFsMetadata (FsMetadata kind (stdlib.fs.file-size path-text)))
              (ErrFsMetadata (io.error-from-status path status))))
          (OkFsMetadata (FsMetadata kind 0)))))))

;: Split a directory payload into entry names.
(define (read-dir-split [entries : String] [separator : char]) : FsStringVector
  (let
    [n : i64 (string-length entries)]
    [items : svec.Vec (svec.new)]
    [start : i64 0]
    [i : i64 0]
    (while (< i n)
      (if (string.char-eq (string-ref entries i) separator)
        (begin
          (if (> i start)
            (svec.push-ref!
              (&mut items)
              (string.substring entries start (- i start)))
            unit)
          (set! start (+ i 1))
          (set! i (+ i 1)))
        (set! i (+ i 1))))
    (if (< start n)
      (svec.push-ref! (&mut items) (string.substring entries start (- n start)))
      unit)
    (FsStringVector items)))

;: Split a newline-delimited legacy directory listing into a vector.
(define (read-dir-split-vec [entries : String]) : FsStringVector
  (read-dir-split entries '\n'))

;: Read one directory and return entry names as a generated String vector.
;:
;: Entries are names only, not joined paths. The runtime filters `.` and `..`.
;: Host directory order is preserved and not guaranteed to be stable; callers
;: that need stable ordering should sort the returned vector. The returned
;: vector storage and entry strings allocate in the active arena.
(define (try-read-dir [path : (& path str)]) : ResultIoStringVector
  (let
    [path-text : String (string.copy path)]
    (if (io.empty-path? path)
      (ErrIoStringVector (io.invalid-path-error path))
      (match (read-dir-payload path-text (cast 0 : u8))
        [(DirectoryPayload entries)
          (OkIoStringVector (read-dir-split entries (cast 0 : char)))]
        [(DirectoryError status)
          (ErrIoStringVector (io.error-from-status path status))]))))

;: Compatibility spelling for callers already migrated to the explicit vector
;: name before `try-read-dir` became vector-backed.
(define (try-read-dir-vec [path : (& path str)]) : ResultIoStringVector
  (try-read-dir path))

;: Remove a file if present. Missing paths are considered already cleaned.
(define (try-remove-file-if-exists [path : (& path str)]) : io.ResultIoUnit
  (let
    [path-text : String (string.copy path)]
    (if (io.empty-path? path)
      (ErrIoUnit (io.invalid-path-error path))
      (let
        [status-path : String (string.copy (& path-text))]
        [status : i64 (stdlib.fs.remove-file-status-owned status-path)]
        [error : io.IoError (io.error-from-owned-status path-text status)]
        (if (or (= status io.io-status-ok) (io.status-expected-absence? status))
          OkIoUnit
          (ErrIoUnit error))))))

;: Remove an empty directory if present. Missing paths are considered cleaned.
(define (try-remove-dir-if-exists [path : (& path str)]) : io.ResultIoUnit
  (let
    [path-text : String (string.copy path)]
    (if (io.empty-path? path)
      (ErrIoUnit (io.invalid-path-error path))
      (let
        [status-path : String (string.copy (& path-text))]
        [status : i64 (stdlib.fs.remove-dir-status-owned status-path)]
        [error : io.IoError (io.error-from-owned-status path-text status)]
        (if (or (= status io.io-status-ok) (io.status-expected-absence? status))
          OkIoUnit
          (ErrIoUnit error))))))

;: Return the host temporary root used by `try-create-temp-dir`.
(define (temp-root) : String
  (if (stdlib.fs.windows?)
    (let
      [name : String "TEMP"]
      (match (env.get (& name))
        [(EnvSomeString value) value]
        [(EnvNoString)
          (let
            [name : String "TMP"]
            (match (env.get (& name))
              [(EnvSomeString value) value]
              [(EnvNoString) "."]))]))
    (let
      [name : String "TMPDIR"]
      (match (env.get (& name))
        [(EnvSomeString value) value]
        [(EnvNoString) "/tmp"]))))

;: Return the process current directory as an owned active-arena String.
;:
;: The returned path is the host-reported cwd; it is not symlink-canonicalized.
;: Host lookup failures return `ErrIoString` with the mapped status.
(define (try-current-dir) : io.ResultIoString
  (let
    [status : i64 (stdlib.fs.current-dir-status)]
    (if (= status io.io-status-ok)
      (OkIoString (stdlib.fs.current-dir))
      (ErrIoString (io.error-from-label "current directory" status)))))

;: Compose one candidate temporary directory basename from prefix, pid, and attempt.
(define (temp-name [prefix : (& prefix str)] [pid : i64] [attempt : i64]) : String
  (let
    [dash : String "-"]
    [prefix-dash : String (str_cat.str-cat prefix dash)]
    [pid-text : String (string.int->string pid)]
    [attempt-text : String (string.int->string attempt)]
    [pid-dash : String (str_cat.str-cat pid-text dash)]
    (str_cat.str-cat prefix-dash pid-dash attempt-text)))

;: Retry temporary directory creation until an unused candidate is found.
(define (create-temp-dir-loop
  [root : (& root str)]
  [prefix : (& prefix str)]
  [pid : i64]
  [attempt : i64]) : io.ResultIoString
  (if (>= attempt stdlib.fs.fs-temp-attempt-limit)
    (ErrIoString
      (IoSystemCode stdlib.fs.fs-status-already-exists (string.copy prefix)))
    (let
      [name : String (stdlib.fs.temp-name prefix pid attempt)]
      [path : String
        (cond
          [(= (string-length root) 0) name]
          [(= (string-length name) 0) (string.copy root)]
          [(stdlib.fs.path-separator?
              (string-ref root (- (string-length root) 1)))
            (if (stdlib.fs.path-separator? (string-ref name 0))
              (let
                [trimmed-name : String
                  (string.substring (& name) 1 (- (string-length name) 1))]
                (str_cat.str-cat root trimmed-name))
              (str_cat.str-cat root name))]
          [(stdlib.fs.path-separator? (string-ref name 0))
            (str_cat.str-cat root name)]
          [else
            (let
              [separator : String (stdlib.fs.path-separator)]
              [root-with-separator : String (str_cat.str-cat root separator)]
              (str_cat.str-cat root-with-separator name))])]
      [status : i64 (stdlib.fs.mkdir-status-owned (string.copy path))]
      (if (= status io.io-status-ok)
        (OkIoString path)
        (if (= status stdlib.fs.fs-status-already-exists)
          (stdlib.fs.create-temp-dir-loop root prefix pid (+ attempt 1))
          (ErrIoString (io.error-from-owned-status path status)))))))

;: Create a unique temporary directory for tool artifacts.
;:
;: The directory is created below `$TMPDIR` on Linux (or `/tmp` when `TMPDIR` is
;: missing), and below `%TEMP%`/`%TMP%` (or `.`) on Windows. The unique name is
;: seeded by the process id (`GetCurrentProcessId` on Windows, `getpid` on
;: Linux) and an attempt counter, retrying on collision.
(define (try-create-temp-dir [prefix : (& prefix str)]) : io.ResultIoString
  (let
    [root : String (stdlib.fs.temp-root)]
    (try-create-temp-dir-in (& root) prefix)))

;: Create a unique directory below `root`, named as `try-create-temp-dir` names
;: its directories.
;:
;: Use it for scratch space that must share a filesystem with `root`, such as
;: an output staged for `try-atomic-replace`. `root` must already exist.
(define (try-create-temp-dir-in [root : (& root str)] [prefix : (& prefix str)]) : io.ResultIoString
  (if (= (string-length prefix) 0)
    (ErrIoString (IoInvalidPath (string.copy prefix)))
    (stdlib.fs.create-temp-dir-loop root prefix (stdlib.fs.process-id) 0)))

;; Inline test coverage.
(cfg
  test
  (define (fs-test-fail [message : (& message str)]) : unit
    (io.panic message)))

(cfg
  test
  (define (fs-test-assert-true [condition : bool] [message : (& message str)]) : unit
    (if condition
      unit
      (fs-test-fail message))))

(cfg
  test
  (define (fs-test-assert-bool-eq
    [actual : bool]
    [expected : bool]
    [message : (& message str)]) : unit
    (fs-test-assert-true (= actual expected) message)))

(cfg
  test
  (define (fs-test-assert-i64-eq
    [actual : i64]
    [expected : i64]
    [message : (& message str)]) : unit
    (fs-test-assert-true (= actual expected) message)))

(cfg
  test
  (define (fs-test-assert-string-eq
    [actual : (& actual str)]
    [expected : (& expected str)]
    [message : (& message str)]) : unit
    (fs-test-assert-true (string.eq actual expected) message)))

(cfg
  test
  (define (fs-path-join-many-api-expected3
    [a : String]
    [b : String]
    [c : String]) : String
    (str_cat.str-cat
      a
      (stdlib.fs.path-separator)
      b
      (stdlib.fs.path-separator)
      c)))

(cfg
  test
  (define (fs-path-join-many-api-expected4
    [a : String]
    [b : String]
    [c : String]
    [d : String]) : String
    (str_cat.str-cat
      (fs-path-join-many-api-expected3 a b c)
      (stdlib.fs.path-separator)
      d)))

(cfg
  test
  (test
    fs-path-join-many-api
    (test.assert-owned-string-eq (path-join-many) "" "path-join-many zero")
    (test.assert-owned-string-eq
      (path-join-many "solo")
      "solo"
      "path-join-many one")
    (test.assert-owned-string-eq
      (path-join-many "left path" "right file")
      (str_cat.str-cat "left path" (path-separator) "right file")
      "path-join-many two")
    (test.assert-owned-string-eq
      (path-join-many "left" "middle" "right")
      (fs-path-join-many-api-expected3 "left" "middle" "right")
      "path-join-many three")
    (test.assert-owned-string-eq
      (path-join-many "left" "middle" "right" "leaf")
      (fs-path-join-many-api-expected4 "left" "middle" "right" "leaf")
      "path-join-many four")
    (test.assert-owned-string-eq
      (path-join-many "left/" "/right" "leaf")
      (str_cat.str-cat "left/right" (path-separator) "leaf")
      "path-join-many duplicate separator")))

(cfg
  test
  (define (fs-test-assert-owned-string-eq
    [actual : String]
    [expected : String]
    [message : (& message str)]) : unit
    (fs-test-assert-string-eq (& actual) (& expected) message)))

(cfg
  test
  (define (fs-test-assert-ok-unit
    [result : io.ResultIoUnit]
    [message : (& message str)]) : unit
    (match result
      [(OkIoUnit) unit]
      [(ErrIoUnit error) (io.panic message)])))

(cfg
  test
  (define (fs-test-assert-err-unit
    [result : io.ResultIoUnit]
    [message : (& message str)]) : unit
    (match result
      [(OkIoUnit) (io.panic message)]
      [(ErrIoUnit error) unit])))

(cfg
  test
  (define (fs-test-assert-not-found-unit
    [result : io.ResultIoUnit]
    [message : (& message str)]) : unit
    (fs-test-assert-err-unit result message)))

(cfg
  test
  (define (fs-test-assert-invalid-unit
    [result : io.ResultIoUnit]
    [message : (& message str)]) : unit
    (fs-test-assert-err-unit result message)))

(cfg
  test
  (define (fs-test-expect-ok-string
    [result : io.ResultIoString]
    [message : (& message str)]) : String
    (match result
      [(OkIoString value) value]
      [(ErrIoString error) (io.panic message)])))

(cfg
  test
  (define (fs-test-expect-ok-string-vector
    [result : ResultIoStringVector]
    [message : (& message str)]) : FsStringVector
    (match result
      [(OkIoStringVector value) value]
      [(ErrIoStringVector error) (io.panic message)])))

(cfg
  test
  (define (fs-test-assert-not-found-string-vector
    [result : ResultIoStringVector]
    [message : (& message str)]) : unit
    (match result
      [(OkIoStringVector _) (io.panic message)]
      [(ErrIoStringVector error) unit])))

(cfg
  test
  (define (fs-test-assert-invalid-string-vector
    [result : ResultIoStringVector]
    [message : (& message str)]) : unit
    (match result
      [(OkIoStringVector _) (io.panic message)]
      [(ErrIoStringVector error) unit])))

(cfg
  test
  (define (fs-test-assert-error-string-vector
    [result : ResultIoStringVector]
    [message : (& message str)]) : unit
    (match result
      [(OkIoStringVector _) (io.panic message)]
      [(ErrIoStringVector _) unit])))

(cfg
  test
  (define (fs-api-test-try-file-exists? [path : (& path str)]) : io.ResultIoBool
    (io.try-file-exists? path)))

(cfg
  test
  (define (fs-api-test-try-read-file [path : (& path str)]) : io.ResultIoBytes
    (io.try-read-file path)))

(cfg
  test
  (define (fs-api-test-try-write-file
    [path : (& path str)]
    [contents : (& contents str)]) : io.ResultIoUnit
    (io.try-write-file path (byte_buf.str-as-bytes contents))))

(cfg
  test
  (define (fs-api-test-fs-path-join
    [left : (& left str)]
    [right : (& right str)]) : String
    (stdlib.fs.path-join left right)))

(cfg
  test
  (define (fs-api-test-fs-path-join-many0) : String
    (stdlib.fs.path-join-many)))

(cfg
  test
  (define (fs-api-test-fs-path-join-many1 [a : String]) : String
    (stdlib.fs.path-join-many a)))

(cfg
  test
  (define (fs-api-test-fs-path-join-many2 [a : String] [b : String]) : String
    (stdlib.fs.path-join-many a b)))

(cfg
  test
  (define (fs-api-test-fs-path-join-many3
    [a : String]
    [b : String]
    [c : String]) : String
    (stdlib.fs.path-join-many a b c)))

(cfg
  test
  (define (fs-api-test-fs-path-join-many4
    [a : String]
    [b : String]
    [c : String]
    [d : String]) : String
    (stdlib.fs.path-join-many a b c d)))

(cfg
  test
  (define (fs-api-test-fs-path-starts-separator? [path : (& path str)]) : bool
    (stdlib.fs.path-starts-separator? path)))

(cfg
  test
  (define (fs-api-test-fs-dirname [path : (& path str)]) : String
    (stdlib.fs.dirname path)))

(cfg
  test
  (define (fs-api-test-fs-basename [path : (& path str)]) : String
    (stdlib.fs.basename path)))

(cfg
  test
  (define (fs-api-test-fs-extension [path : (& path str)]) : String
    (stdlib.fs.extension path)))

(cfg
  test
  (define (fs-api-test-fs-path-normalize [path : (& path str)]) : String
    (stdlib.fs.path-normalize path)))

(cfg
  test
  (define (fs-api-test-fs-path-absolute? [path : (& path str)]) : bool
    (stdlib.fs.path-absolute? path)))

(cfg
  test
  (define (fs-api-test-fs-path-safe-relative? [path : (& path str)]) : bool
    (stdlib.fs.path-safe-relative? path)))

(cfg
  test
  (define (fs-api-test-try-mkdir [path : (& path str)]) : io.ResultIoUnit
    (stdlib.fs.try-mkdir path)))

(cfg
  test
  (define (fs-api-test-try-mkdir-if-missing [path : (& path str)]) : io.ResultIoUnit
    (stdlib.fs.try-mkdir-if-missing path)))

(cfg
  test
  (define (fs-api-test-try-remove-file [path : (& path str)]) : io.ResultIoUnit
    (stdlib.fs.try-remove-file path)))

(cfg
  test
  (define (fs-api-test-try-remove-dir [path : (& path str)]) : io.ResultIoUnit
    (stdlib.fs.try-remove-dir path)))

(cfg
  test
  (define (fs-api-test-try-rename
    [source : (& source str)]
    [destination : (& destination str)]) : io.ResultIoUnit
    (stdlib.fs.try-rename source destination)))

(cfg
  test
  (define (fs-api-test-try-read-dir [path : (& path str)]) : ResultIoStringVector
    (stdlib.fs.try-read-dir path)))

(cfg
  test
  (define (fs-api-test-try-read-dir-vec [path : (& path str)]) : ResultIoStringVector
    (stdlib.fs.try-read-dir-vec path)))

(cfg
  test
  (define (fs-api-test-try-file-kind [path : (& path str)]) : ResultFsFileKind
    (stdlib.fs.try-file-kind path)))

(cfg
  test
  (define (fs-api-test-try-file-metadata [path : (& path str)]) : ResultFsMetadata
    (stdlib.fs.try-file-metadata path)))

(cfg
  test
  (define (fs-api-test-fs-file-kind-status [path : (& path str)]) : i64
    (stdlib.fs.file-kind-status path)))

(cfg
  test
  (define (fs-api-test-fs-file-size-status [path : (& path str)]) : i64
    (stdlib.fs.file-size-status path)))

(cfg
  test
  (define (fs-api-test-fs-file-size [path : (& path str)]) : i64
    (stdlib.fs.file-size path)))

(cfg
  test
  (define (fs-api-test-try-remove-file-if-exists [path : (& path str)]) : io.ResultIoUnit
    (stdlib.fs.try-remove-file-if-exists path)))

(cfg
  test
  (define (fs-api-test-try-remove-dir-if-exists [path : (& path str)]) : io.ResultIoUnit
    (stdlib.fs.try-remove-dir-if-exists path)))

(cfg
  test
  (define (fs-api-test-try-create-temp-dir [prefix : (& prefix str)]) : io.ResultIoString
    (stdlib.fs.try-create-temp-dir prefix)))

(cfg
  test
  (define (fs-test-assert-exists
    [path : (& path str)]
    [expected : bool]
    [message : String]) : unit
    (match (fs-api-test-try-file-exists? path)
      [(OkIoBool exists) (fs-test-assert-bool-eq exists expected message)]
      [(ErrIoBool error) (io.panic message)])))

(cfg
  test
  (define (fs-test-expect-file-kind
    [result : ResultFsFileKind]
    [message : (& message str)]) : FsFileKind
    (match result
      [(OkFsFileKind kind) kind]
      [(ErrFsFileKind error) (io.panic message)])))

(cfg
  test
  (define (fs-test-expect-file-metadata
    [result : ResultFsMetadata]
    [message : (& message str)]) : FsMetadata
    (match result
      [(OkFsMetadata metadata) metadata]
      [(ErrFsMetadata error) (io.panic message)])))

(cfg
  test
  (define (fs-test-assert-file-kind-regular
    [path : (& path str)]
    [message : String]) : unit
    (match (fs-test-expect-file-kind (fs-api-test-try-file-kind path) message)
      [(FsFileRegular) unit]
      [_ (io.panic message)])))

(cfg
  test
  (define (fs-test-assert-file-kind-directory
    [path : (& path str)]
    [message : String]) : unit
    (match (fs-test-expect-file-kind (fs-api-test-try-file-kind path) message)
      [(FsFileDirectory) unit]
      [_ (io.panic message)])))

(cfg
  test
  (define (fs-test-assert-file-kind-not-found
    [path : (& path str)]
    [message : String]) : unit
    (match (fs-api-test-try-file-kind path)
      [(ErrFsFileKind error) unit]
      [(OkFsFileKind _) (io.panic message)])))

(cfg
  test
  (define (fs-test-assert-file-kind-invalid
    [path : (& path str)]
    [message : String]) : unit
    (match (fs-api-test-try-file-kind path)
      [(ErrFsFileKind error) unit]
      [(OkFsFileKind _) (io.panic message)])))

(cfg
  test
  (define (fs-test-assert-file-metadata-regular-size
    [path : (& path str)]
    [expected-size : i64]
    [message : String]) : unit
    (let
      [metadata : FsMetadata
        (fs-test-expect-file-metadata
          (fs-api-test-try-file-metadata path)
          message)]
      (match (metadata-kind metadata)
        [(FsFileRegular) unit]
        [_ (io.panic message)])
      (fs-test-assert-i64-eq (metadata-size metadata) expected-size message))))

(cfg
  test
  (define (fs-test-assert-file-metadata-directory
    [path : (& path str)]
    [message : String]) : unit
    (match (metadata-kind
      (fs-test-expect-file-metadata
        (fs-api-test-try-file-metadata path)
        message))
      [(FsFileDirectory) unit]
      [_ (io.panic message)])))

(cfg
  test
  (define (fs-test-assert-file-metadata-not-found
    [path : (& path str)]
    [message : String]) : unit
    (match (fs-api-test-try-file-metadata path)
      [(ErrFsMetadata error) unit]
      [(OkFsMetadata _) (io.panic message)])))

(cfg
  test
  (define (fs-test-assert-file-metadata-invalid
    [path : (& path str)]
    [message : String]) : unit
    (match (fs-api-test-try-file-metadata path)
      [(ErrFsMetadata error) unit]
      [(OkFsMetadata _) (io.panic message)])))

(cfg
  test
  (define (fs-test-assert-runtime-metadata-regular
    [path : (& path str)]
    [expected-size : i64]
    [message : String]) : unit
    (fs-test-assert-i64-eq
      (fs-api-test-fs-file-kind-status path)
      fs-file-kind-regular-code
      message)
    (fs-test-assert-i64-eq
      (fs-api-test-fs-file-size-status path)
      io.io-status-ok
      message)
    (fs-test-assert-i64-eq
      (fs-api-test-fs-file-size path)
      expected-size
      message)))

(cfg
  test
  (define (fs-test-assert-runtime-metadata-directory
    [path : (& path str)]
    [message : String]) : unit
    (fs-test-assert-i64-eq
      (fs-api-test-fs-file-kind-status path)
      fs-file-kind-directory-code
      message)
    (fs-test-assert-i64-eq
      (fs-api-test-fs-file-size-status path)
      io.io-status-ok
      message)
    (fs-test-assert-i64-eq (fs-api-test-fs-file-size path) 0 message)))

(cfg
  test
  (define (fs-test-assert-runtime-metadata-not-found
    [path : (& path str)]
    [message : String]) : unit
    (fs-test-assert-i64-eq
      (fs-api-test-fs-file-kind-status path)
      io.io-status-not-found
      message)
    (fs-test-assert-i64-eq
      (fs-api-test-fs-file-size-status path)
      io.io-status-not-found
      message)
    (fs-test-assert-i64-eq (fs-api-test-fs-file-size path) 0 message)))

(cfg
  test
  (define (fs-test-assert-string-vector3
    [items : FsStringVector]
    [first : String]
    [second : String]
    [third : String]
    [message : String]) : unit
    (fs-test-assert-i64-eq (stdlib.fs.string-vector-len (& items)) 3 message)
    (fs-test-assert-owned-string-eq
      (stdlib.fs.string-vector-get (& items) 0 "missing")
      first
      message)
    (fs-test-assert-owned-string-eq
      (stdlib.fs.string-vector-get (& items) 1 "missing")
      second
      message)
    (fs-test-assert-owned-string-eq
      (stdlib.fs.string-vector-get (& items) 2 "missing")
      third
      message)))

(cfg
  test
  (define (fs-test-assert-file-contents
    [path : (& path str)]
    [expected : String]
    [message : String]) : unit
    (match (fs-api-test-try-read-file path)
      [(OkIoBytes contents)
        (fs-test-assert-owned-string-eq
          (byte_buf.to-string contents)
          expected
          message)]
      [(ErrIoBytes error) (io.panic message)])))

(cfg
  test
  (define (fs-test-assert-created-temp-dir) : unit
    (let
      [dir-a : String
        (fs-test-expect-ok-string
          (fs-api-test-try-create-temp-dir "typelisp fs test")
          "create temp dir a: ")]
      [dir-b : String
        (fs-test-expect-ok-string
          (fs-api-test-try-create-temp-dir "typelisp fs test")
          "create temp dir b: ")]
      (fs-test-assert-true
        (not (string.eq dir-a dir-b))
        "temp directories are unique")
      (fs-test-assert-exists dir-a true "temp dir a exists")
      (fs-test-assert-exists dir-b true "temp dir b exists"))))

(cfg
  test
  (define (fs-test-assert-created-temp-dir-in) : unit
    (let
      [root : String
        (fs-test-expect-ok-string
          (fs-api-test-try-create-temp-dir "typelisp fs root")
          "create temp root: ")]
      [prefix : String ".typelisp-in"]
      [dir-a : String
        (fs-test-expect-ok-string
          (try-create-temp-dir-in (& root) (& prefix))
          "create dir in root a: ")]
      [dir-b : String
        (fs-test-expect-ok-string
          (try-create-temp-dir-in (& root) (& prefix))
          "create dir in root b: ")]
      [missing : String (fs-api-test-fs-path-join (& root) "missing")]
      [empty : String ""]
      (fs-test-assert-true
        (not (string.eq dir-a dir-b))
        "directories in a root are unique")
      (fs-test-assert-true
        (string.eq (dirname (& dir-a)) root)
        "directory is created directly below the root")
      (fs-test-assert-exists (& dir-a) true "dir in root a exists")
      (fs-test-assert-exists (& dir-b) true "dir in root b exists")
      (match (try-create-temp-dir-in (& root) (& empty))
        [(ErrIoString _) unit]
        [(OkIoString _)
          (io.panic "empty prefix below a root unexpectedly succeeded")])
      (match (try-create-temp-dir-in (& missing) (& prefix))
        [(ErrIoString _) unit]
        [(OkIoString _) (io.panic "missing root unexpectedly succeeded")])
      (fs-test-assert-ok-unit
        (fs-api-test-try-remove-dir (& dir-a))
        "remove dir a: ")
      (fs-test-assert-ok-unit
        (fs-api-test-try-remove-dir (& dir-b))
        "remove dir b: ")
      (fs-test-assert-ok-unit
        (fs-api-test-try-remove-dir (& root))
        "remove root: "))))

(cfg
  test
  (define (fs-test-assert-invalid-temp-dir) : unit
    (match (fs-api-test-try-create-temp-dir "")
      [(ErrIoString _) unit]
      [(OkIoString _) (io.panic "empty temp prefix unexpectedly succeeded")])))

(cfg
  test
  (define (fs-test-assert-mkdir-if-missing
    [parent : (& parent str)]
    [cleanup : bool]) : unit
    (let
      [dir : String (fs-api-test-fs-path-join parent "mkdir-if-missing")]
      (fs-test-assert-ok-unit
        (fs-api-test-try-mkdir-if-missing dir)
        "mkdir-if-missing new dir: ")
      (fs-test-assert-exists dir true "mkdir-if-missing dir exists")
      (fs-test-assert-ok-unit
        (fs-api-test-try-mkdir-if-missing dir)
        "mkdir-if-missing existing dir: ")
      (if cleanup
        (fs-test-assert-ok-unit
          (fs-api-test-try-remove-dir dir)
          "mkdir-if-missing cleanup dir: ")
        unit))))

(cfg
  test
  (define (fs-test-assert-linux-rename-api [root : (& root str)]) : unit
    (let
      [file-source : String
        (fs-api-test-fs-path-join root "rename source with space.txt")]
      [file-destination : String
        (fs-api-test-fs-path-join root "rename destination with space.txt")]
      [replace-source : String
        (fs-api-test-fs-path-join root "replace source.txt")]
      [replace-destination : String
        (fs-api-test-fs-path-join root "replace destination.txt")]
      [dir-source : String
        (fs-api-test-fs-path-join root "dir source with space")]
      [dir-destination : String
        (fs-api-test-fs-path-join root "dir destination with space")]
      [missing-source : String
        (fs-api-test-fs-path-join root "missing source.txt")]
      [missing-destination : String
        (fs-api-test-fs-path-join root "missing destination.txt")]
      (fs-test-assert-ok-unit
        (fs-api-test-try-write-file file-source "alpha")
        "write rename source: ")
      (fs-test-assert-ok-unit
        (fs-api-test-try-rename file-source file-destination)
        "rename file with spaces: ")
      (fs-test-assert-exists file-source false "renamed source is gone")
      (fs-test-assert-exists file-destination true "renamed destination exists")
      (fs-test-assert-file-contents
        file-destination
        "alpha"
        "renamed destination preserves contents")
      (fs-test-assert-not-found-unit
        (fs-api-test-try-rename missing-source missing-destination)
        "missing rename source is not found")
      (fs-test-assert-invalid-unit
        (fs-api-test-try-rename "" file-destination)
        "empty rename source is invalid")
      (fs-test-assert-invalid-unit
        (fs-api-test-try-rename file-destination "")
        "empty rename destination is invalid")
      (fs-test-assert-ok-unit
        (fs-api-test-try-write-file replace-source "replacement")
        "write replacement source: ")
      (fs-test-assert-ok-unit
        (fs-api-test-try-write-file replace-destination "old")
        "write replacement destination: ")
      (fs-test-assert-ok-unit
        (fs-api-test-try-rename replace-source replace-destination)
        "rename replaces existing file: ")
      (fs-test-assert-exists replace-source false "replacement source is gone")
      (fs-test-assert-file-contents
        replace-destination
        "replacement"
        "rename replacement policy overwrites destination")
      (fs-test-assert-ok-unit
        (fs-api-test-try-mkdir dir-source)
        "create rename dir source: ")
      (fs-test-assert-ok-unit
        (fs-api-test-try-rename dir-source dir-destination)
        "rename directory with spaces: ")
      (fs-test-assert-exists
        dir-source
        false
        "renamed directory source is gone")
      (fs-test-assert-exists
        dir-destination
        true
        "renamed directory destination exists")
      (fs-test-assert-ok-unit
        (fs-api-test-try-remove-file file-destination)
        "cleanup renamed file: ")
      (fs-test-assert-ok-unit
        (fs-api-test-try-remove-file replace-destination)
        "cleanup replacement file: ")
      (fs-test-assert-ok-unit
        (fs-api-test-try-remove-dir dir-destination)
        "cleanup renamed directory: "))))

(cfg
  test
  (define (fs-test-assert-windows-rename-api) : unit
    (fs-test-assert-not-found-unit
      (fs-api-test-try-rename "windows source" "windows destination")
      "windows missing rename source reports not found")
    (fs-test-assert-invalid-unit
      (fs-api-test-try-rename "" "windows destination")
      "windows empty rename source is invalid")
    (fs-test-assert-invalid-unit
      (fs-api-test-try-rename "windows source" "")
      "windows empty rename destination is invalid")))

(cfg
  (all test windows)
  (define (fs-test-assert-windows-status) : unit
    (fs-test-assert-i64-eq
      (fs-windows-error-status 2)
      io.io-status-not-found
      "windows error 2 is not found")
    (fs-test-assert-i64-eq
      (fs-windows-error-status 3)
      io.io-status-not-directory
      "windows error 3 is not a directory")
    (fs-test-assert-i64-eq
      (fs-windows-error-status 5)
      io.io-status-permission-denied
      "windows error 5 is permission denied")
    (fs-test-assert-i64-eq
      (fs-windows-error-status 32)
      32
      "windows sharing violation stays a system code")
    (fs-test-assert-i64-eq
      (fs-windows-error-status 33)
      33
      "windows lock violation stays a system code")
    (fs-test-assert-i64-eq
      (fs-windows-error-status 80)
      fs-status-already-exists
      "windows error 80 is already exists")
    (fs-test-assert-i64-eq
      (fs-windows-error-status 145)
      145
      "windows directory-not-empty stays a system code")
    (fs-test-assert-i64-eq
      (fs-windows-error-status 183)
      fs-status-already-exists
      "windows error 183 is already exists")
    (fs-test-assert-i64-eq
      (fs-windows-error-status 267)
      io.io-status-not-directory
      "windows error 267 is not a directory")
    (let
      [dir : String
        (fs-test-expect-ok-string
          (fs-api-test-try-create-temp-dir "typelisp fs windows status test")
          "create windows status temp dir: ")]
      [file : String (fs-api-test-fs-path-join dir "artifact.s")]
      (fs-test-assert-ok-unit
        (fs-api-test-try-write-file file "data")
        "write windows status artifact: ")
      (let
        [file-status : i64 (remove-file-status dir)]
        [dir-status : i64 (remove-dir-status dir)]
        (fs-test-assert-i64-eq
          file-status
          io.io-status-permission-denied
          "windows remove-file-status on a directory is permission denied")
        (fs-test-assert-true
          (and
            (not (= dir-status io.io-status-ok))
            (not (= dir-status io.io-status-not-found)))
          "windows remove-dir-status on a non-empty directory is not not-found")
        (fs-test-assert-ok-unit
          (fs-api-test-try-remove-file file)
          "cleanup windows status artifact: ")
        (fs-test-assert-ok-unit
          (fs-api-test-try-remove-dir dir)
          "cleanup windows status temp dir: ")))))

(cfg
  test
  (define (fs-test-assert-read-dir-api [root : (& root str)]) : unit
    (let
      [file-a : String (fs-api-test-fs-path-join root "alpha.txt")]
      [file-b : String (fs-api-test-fs-path-join root "beta data.txt")]
      [child-dir : String (fs-api-test-fs-path-join root "child-dir")]
      [missing : String (fs-api-test-fs-path-join root "missing")]
      (fs-test-assert-ok-unit
        (fs-api-test-try-write-file file-a "alpha")
        "read-dir file a: ")
      (fs-test-assert-ok-unit
        (fs-api-test-try-write-file file-b "beta")
        "read-dir file b: ")
      (fs-test-assert-ok-unit
        (fs-api-test-try-mkdir child-dir)
        "read-dir child dir: ")
      (let
        [entries : FsStringVector
          (fs-test-expect-ok-string-vector
            (fs-api-test-try-read-dir root)
            "read dir: ")]
        [entries-vec : FsStringVector
          (fs-test-expect-ok-string-vector
            (fs-api-test-try-read-dir-vec root)
            "read dir vec: ")]
        (fs-test-assert-true
          (stdlib.fs.string-vector-contains? (& entries) "alpha.txt")
          "read-dir includes first file name")
        (fs-test-assert-true
          (stdlib.fs.string-vector-contains? (& entries) "beta data.txt")
          "read-dir includes second file name")
        (fs-test-assert-true
          (stdlib.fs.string-vector-contains? (& entries) "child-dir")
          "read-dir includes subdirectory name")
        (test.assert-false
          (stdlib.fs.string-vector-contains? (& entries) ".")
          "read-dir filters dot")
        (test.assert-false
          (stdlib.fs.string-vector-contains? (& entries) "..")
          "read-dir filters dotdot")
        (fs-test-assert-true
          (stdlib.fs.string-vector-contains? (& entries-vec) "alpha.txt")
          "read-dir vec includes first file name")
        (fs-test-assert-true
          (stdlib.fs.string-vector-contains? (& entries-vec) "beta data.txt")
          "read-dir vec includes second file name")
        (fs-test-assert-true
          (stdlib.fs.string-vector-contains? (& entries-vec) "child-dir")
          "read-dir vec includes subdirectory name")
        (test.assert-false
          (stdlib.fs.string-vector-contains? (& entries-vec) ".")
          "read-dir vec filters dot")
        (test.assert-false
          (stdlib.fs.string-vector-contains? (& entries-vec) "..")
          "read-dir vec filters dotdot")
        (fs-test-assert-not-found-string-vector
          (fs-api-test-try-read-dir missing)
          "read-dir missing path reports not found")
        (fs-test-assert-error-string-vector
          (fs-api-test-try-read-dir file-a)
          "read-dir file path reports an IoError")
        (fs-test-assert-invalid-string-vector
          (fs-api-test-try-read-dir "")
          "read-dir empty path invalid")
        (fs-test-assert-ok-unit
          (fs-api-test-try-remove-file file-a)
          "cleanup read-dir file a: ")
        (fs-test-assert-ok-unit
          (fs-api-test-try-remove-file file-b)
          "cleanup read-dir file b: ")
        (fs-test-assert-ok-unit
          (fs-api-test-try-remove-dir child-dir)
          "cleanup read-dir child: ")))))

(cfg
  test
  (define (fs-test-drive-absolute? [path : String]) : bool
    (and
      (> (string-length path) 2)
      (= (string-ref path 1) ':')
      (stdlib.fs.path-separator? (string-ref path 2)))))

(cfg
  test
  (define (fs-test-assert-current-dir-api) : unit
    (fs-test-assert-i64-eq
      (stdlib.fs.current-dir-status)
      io.io-status-ok
      "current dir status ok")
    (let
      [direct-cwd : String (stdlib.fs.current-dir)]
      (fs-test-assert-true
        (> (string-length direct-cwd) 0)
        "direct current dir is non-empty"))
    (match (stdlib.fs.try-current-dir)
      [(OkIoString cwd)
        (fs-test-assert-true
          (> (string-length cwd) 0)
          "current dir is non-empty")
        (fs-test-assert-true
          (if (stdlib.fs.windows?)
            (if (fs-api-test-fs-path-starts-separator? cwd)
              true
              (fs-test-drive-absolute? cwd))
            (fs-api-test-fs-path-starts-separator? cwd))
          "current dir has rooted shape")]
      [(ErrIoString _)
        (fs-test-assert-true false "current dir unexpectedly failed")])))

(cfg
  test
  (define (fs-test-assert-raw-structure-bounds) : unit
    (begin
      (fs-test-assert-true
        (<=
          (+
            fs-windows-find-data-name-offset
            fs-windows-find-data-name-capacity)
          fs-windows-find-data-size)
        "WIN32_FIND_DATAW name field fits allocated storage")
      (fs-test-assert-true
        (<=
          (+ fs-windows-file-attributes-offset 4)
          fs-windows-file-attribute-data-size)
        "WIN32_FILE_ATTRIBUTE_DATA attributes fit allocated storage")
      (fs-test-assert-true
        (<=
          (+ fs-windows-file-size-high-offset 4)
          fs-windows-file-attribute-data-size)
        "WIN32_FILE_ATTRIBUTE_DATA high size fits allocated storage")
      (fs-test-assert-true
        (<=
          (+ fs-windows-file-size-low-offset 4)
          fs-windows-file-attribute-data-size)
        "WIN32_FILE_ATTRIBUTE_DATA low size fits allocated storage")
      (cfg
        windows
        unit
        (begin
          (fs-test-assert-true
            (<= (+ fs-linux-stat-mode-offset 4) fs-linux-stat-buffer-size)
            "Linux stat mode fits allocated storage")
          (fs-test-assert-true
            (<= (+ fs-linux-stat-size-offset 8) fs-linux-stat-buffer-size)
            "Linux stat size fits allocated storage"))))))

(cfg
  test
  (define (fs-test-assert-metadata-byte-decode) : unit
    (let
      [bytes : (__tl_dyn-array u8) (__tl_make-array u8 8)]
      (set! (array-ref bytes 0) (cast 1 : u8))
      (set! (array-ref bytes 1) (cast 2 : u8))
      (set! (array-ref bytes 2) (cast 3 : u8))
      (set! (array-ref bytes 3) (cast 4 : u8))
      (set! (array-ref bytes 4) (cast 5 : u8))
      (set! (array-ref bytes 5) (cast 6 : u8))
      (set! (array-ref bytes 6) (cast 7 : u8))
      (set! (array-ref bytes 7) (cast 8 : u8))
      (fs-test-assert-i64-eq
        (cast (metadata-read-u32-from (& bytes) 0) : i64)
        0x04030201
        "owned metadata u32 byte decode")
      (fs-test-assert-i64-eq
        (metadata-read-i64-from (& bytes) 0)
        0x0807060504030201
        "owned metadata i64 byte decode"))))

(cfg
  (all test (not windows))
  (define (fs-test-linux-dirent-page [reclen : i64] [terminated : bool]) : (__tl_dyn-array
      u8)
    (let
      [bytes : (__tl_dyn-array u8) (__tl_make-array u8 24)]
      (set! (array-ref bytes 16) (cast reclen : u8))
      (set! (array-ref bytes 17) (cast 0 : u8))
      (set! (array-ref bytes 19) (cast 'a' : u8))
      (set!
        (array-ref bytes 20)
        (if terminated
          (cast 0 : u8)
          (cast 'b' : u8)))
      (set!
        (array-ref bytes 21)
        (if terminated
          (cast 0 : u8)
          (cast 'c' : u8)))
      (set!
        (array-ref bytes 22)
        (if terminated
          (cast 0 : u8)
          (cast 'd' : u8)))
      (set!
        (array-ref bytes 23)
        (if terminated
          (cast 0 : u8)
          (cast 'e' : u8)))
      bytes)))

(cfg
  (all test (not windows))
  (define (fs-test-assert-linux-dirent-bounds) : unit
    (let
      [valid : (__tl_dyn-array u8) (fs-test-linux-dirent-page 24 true)]
      [valid-out : byte_buf_core.ByteBufBuilder
        (byte_buf_core.ByteBufBuilder (__tl_make-array u8 0) 0)]
      [valid-result : bool
        (linux-read-dir-append-page!
          (clone.deep valid)
          24
          (&mut valid-out)
          (cast '\n' : u8))]
      [valid-text : String (read-dir-bytes-string (&mut valid-out))]
      [short : (__tl_dyn-array u8) (fs-test-linux-dirent-page 19 true)]
      [short-out : byte_buf_core.ByteBufBuilder
        (byte_buf_core.ByteBufBuilder (__tl_make-array u8 0) 0)]
      [unterminated : (__tl_dyn-array u8) (fs-test-linux-dirent-page 24 false)]
      [unterminated-out : byte_buf_core.ByteBufBuilder
        (byte_buf_core.ByteBufBuilder (__tl_make-array u8 0) 0)]
      [oversized : (__tl_dyn-array u8) (fs-test-linux-dirent-page 24 true)]
      [oversized-out : byte_buf_core.ByteBufBuilder
        (byte_buf_core.ByteBufBuilder (__tl_make-array u8 0) 0)]
      (fs-test-assert-true valid-result "valid Linux dirent page")
      (fs-test-assert-owned-string-eq
        valid-text
        "a\n"
        "valid Linux dirent name")
      (test.assert-false
        (linux-read-dir-append-page! short 24 (&mut short-out) (cast '\n' : u8))
        "short Linux dirent record rejected")
      (test.assert-false
        (linux-read-dir-append-page!
          unterminated
          24
          (&mut unterminated-out)
          (cast '\n' : u8))
        "unterminated Linux dirent name rejected")
      (test.assert-false
        (linux-read-dir-append-page!
          oversized
          25
          (&mut oversized-out)
          (cast '\n' : u8))
        "oversized Linux dirent byte count rejected"))))

(cfg
  test
  (define (fs-test-assert-windows-nt-create-abi) : unit
    (fs-test-assert-i64-eq
      (comptime (size-of (type FsWindowsUnicodeString)))
      16
      "UNICODE_STRING x64 size")
    (fs-test-assert-i64-eq
      (comptime (offset-of (type FsWindowsUnicodeString) length))
      0
      "UNICODE_STRING.Length offset")
    (fs-test-assert-i64-eq
      (comptime (offset-of (type FsWindowsUnicodeString) maximum-length))
      2
      "UNICODE_STRING.MaximumLength offset")
    (fs-test-assert-i64-eq
      (comptime (offset-of (type FsWindowsUnicodeString) buffer))
      8
      "UNICODE_STRING.Buffer offset")
    (fs-test-assert-i64-eq
      (comptime (size-of (type FsWindowsObjectAttributes)))
      48
      "OBJECT_ATTRIBUTES x64 size")
    (fs-test-assert-i64-eq
      (comptime (offset-of (type FsWindowsObjectAttributes) length))
      0
      "OBJECT_ATTRIBUTES.Length offset")
    (fs-test-assert-i64-eq
      (comptime (offset-of (type FsWindowsObjectAttributes) root-directory))
      8
      "OBJECT_ATTRIBUTES.RootDirectory offset")
    (fs-test-assert-i64-eq
      (comptime (offset-of (type FsWindowsObjectAttributes) object-name))
      16
      "OBJECT_ATTRIBUTES.ObjectName offset")
    (fs-test-assert-i64-eq
      (comptime (offset-of (type FsWindowsObjectAttributes) attributes))
      24
      "OBJECT_ATTRIBUTES.Attributes offset")
    (fs-test-assert-i64-eq
      (comptime
        (offset-of (type FsWindowsObjectAttributes) security-descriptor))
      32
      "OBJECT_ATTRIBUTES.SecurityDescriptor offset")
    (fs-test-assert-i64-eq
      (comptime
        (offset-of (type FsWindowsObjectAttributes) security-quality-of-service))
      40
      "OBJECT_ATTRIBUTES.SecurityQualityOfService offset")
    (fs-test-assert-i64-eq
      (comptime (size-of (type FsWindowsIoStatusBlock)))
      16
      "IO_STATUS_BLOCK x64 size")
    (fs-test-assert-i64-eq
      (comptime (offset-of (type FsWindowsIoStatusBlock) status-or-pointer))
      0
      "IO_STATUS_BLOCK status union offset")
    (fs-test-assert-i64-eq
      (comptime (offset-of (type FsWindowsIoStatusBlock) information))
      8
      "IO_STATUS_BLOCK.Information offset")
    (fs-test-assert-i64-eq (comptime (size-of (type i32))) 4 "NTSTATUS width")
    (fs-test-assert-i64-eq
      (comptime (size-of (type i64)))
      8
      "Windows handle width")
    (fs-test-assert-i64-eq
      (cast fs-windows-obj-case-insensitive : i64)
      64
      "OBJ_CASE_INSENSITIVE value")
    (fs-test-assert-i64-eq
      (cast fs-windows-obj-dont-reparse : i64)
      4096
      "OBJ_DONT_REPARSE value")
    (fs-test-assert-i64-eq
      (cast fs-windows-file-open-reparse-point : i64)
      2097152
      "FILE_OPEN_REPARSE_POINT value")
    (fs-test-assert-i64-eq
      (cast fs-windows-file-create : i64)
      2
      "FILE_CREATE value")
    (fs-test-assert-i64-eq
      (cast fs-windows-file-open : i64)
      1
      "FILE_OPEN value")
    (fs-test-assert-i64-eq
      (cast fs-windows-file-directory-file : i64)
      1
      "FILE_DIRECTORY_FILE value")
    (fs-test-assert-i64-eq
      (cast fs-windows-file-write-data : i64)
      2
      "FILE_WRITE_DATA value")
    (fs-test-assert-i64-eq
      (cast fs-windows-file-read-data : i64)
      1
      "FILE_READ_DATA value")
    (fs-test-assert-i64-eq
      (cast fs-windows-file-list-directory : i64)
      1
      "FILE_LIST_DIRECTORY value")
    (fs-test-assert-i64-eq
      (cast fs-windows-file-non-directory-file : i64)
      64
      "FILE_NON_DIRECTORY_FILE value")
    (fs-test-assert-i64-eq
      (cast fs-windows-file-synchronous-io-nonalert : i64)
      32
      "FILE_SYNCHRONOUS_IO_NONALERT value")
    (fs-test-assert-i64-eq
      (cast fs-windows-file-attribute-normal : i64)
      128
      "FILE_ATTRIBUTE_NORMAL value")
    (fs-test-assert-i64-eq
      (cast fs-windows-file-share-read : i64)
      1
      "FILE_SHARE_READ value")
    (fs-test-assert-i64-eq
      (cast fs-windows-file-share-write : i64)
      2
      "FILE_SHARE_WRITE value")
    (fs-test-assert-i64-eq
      (cast fs-windows-file-share-delete : i64)
      4
      "FILE_SHARE_DELETE value")
    (fs-test-assert-i64-eq
      (cast fs-windows-synchronize : i64)
      1048576
      "SYNCHRONIZE value")
    (fs-test-assert-true
      (windows-nt-create-ok?
        (fs-windows-nt-create-result-from-status (cast 0 : i32) 91))
      "NT_SUCCESS maps to ok")
    (fs-test-assert-i64-eq
      (windows-nt-create-handle-or
        (fs-windows-nt-create-result-from-status (cast 0 : i32) 91)
        -1)
      91
      "NT_SUCCESS preserves handle")
    (fs-test-assert-true
      (windows-nt-create-already-exists?
        (fs-windows-nt-create-result-from-status (cast -1073741771 : i32) -1))
      "STATUS_OBJECT_NAME_COLLISION maps once")
    (fs-test-assert-true
      (windows-nt-create-reparse-point?
        (fs-windows-nt-create-result-from-status (cast -1073740533 : i32) -1))
      "STATUS_REPARSE_POINT_ENCOUNTERED maps once")
    (fs-test-assert-true
      (windows-nt-create-not-found?
        (fs-windows-nt-create-result-from-status (cast -1073741772 : i32) -1))
      "STATUS_OBJECT_NAME_NOT_FOUND maps once")
    (fs-test-assert-true
      (windows-nt-create-not-found?
        (fs-windows-nt-create-result-from-status (cast -1073741766 : i32) -1))
      "STATUS_OBJECT_PATH_NOT_FOUND maps once")
    (fs-test-assert-true
      (windows-nt-create-access-denied?
        (fs-windows-nt-create-result-from-status (cast -1073741790 : i32) -1))
      "STATUS_ACCESS_DENIED maps once")
    (fs-test-assert-true
      (windows-nt-create-failed?
        (fs-windows-nt-create-result-from-status (cast -1 : i32) -1))
      "unknown NTSTATUS maps to stable failure")))

(cfg
  test
  (define (fs-test-api-main) : i64
    (let
      [joined : String (fs-api-test-fs-path-join "left path" "right file")]
      [expected-join : String
        (str_cat.str-cat "left path" (stdlib.fs.path-separator) "right file")]
      (begin
        (fs-test-assert-windows-nt-create-abi)
        (fs-test-assert-raw-structure-bounds)
        (fs-test-assert-metadata-byte-decode)
        (cfg
          windows
          (fs-test-assert-windows-status)
          (fs-test-assert-linux-dirent-bounds))
        (fs-test-assert-owned-string-eq
          joined
          (string.copy expected-join)
          "path join inserts separator")
        (fs-test-assert-owned-string-eq
          (fs-api-test-fs-path-join "left/" "/right")
          "left/right"
          "path join avoids duplicate separator")
        (fs-test-assert-owned-string-eq
          (fs-api-test-fs-path-join-many0)
          ""
          "path join many zero segments")
        (fs-test-assert-owned-string-eq
          (fs-api-test-fs-path-join-many1 "solo")
          "solo"
          "path join many one segment")
        (fs-test-assert-owned-string-eq
          (fs-api-test-fs-path-join-many2 "left path" "right file")
          expected-join
          "path join many two segments")
        (fs-test-assert-owned-string-eq
          (fs-api-test-fs-path-join-many3 "left" "middle" "right")
          (str_cat.str-cat
            "left"
            (stdlib.fs.path-separator)
            "middle"
            (stdlib.fs.path-separator)
            "right")
          "path join many three segments")
        (fs-test-assert-owned-string-eq
          (fs-api-test-fs-path-join-many4 "left" "middle" "right" "leaf")
          (str_cat.str-cat
            "left"
            (stdlib.fs.path-separator)
            "middle"
            (stdlib.fs.path-separator)
            "right"
            (stdlib.fs.path-separator)
            "leaf")
          "path join many four segments")
        (fs-test-assert-owned-string-eq
          (fs-api-test-fs-path-join-many3 "left/" "/right" "leaf")
          (str_cat.str-cat "left/right" (stdlib.fs.path-separator) "leaf")
          "path join many avoids duplicate separator")
        (fs-test-assert-string-vector3
          (stdlib.fs.read-dir-split-vec "first\nsecond\nthird\n")
          "first"
          "second"
          "third"
          "read-dir split vec preserves payload order")
        ;; Pure path-string helpers (separator-agnostic; `/` cases are
        ;; stable on both Linux and Windows).
        (fs-test-assert-owned-string-eq
          (fs-api-test-fs-dirname "src/app/main.tl")
          "src/app"
          "dirname strips final component")
        (fs-test-assert-owned-string-eq
          (fs-api-test-fs-dirname "main.tl")
          "."
          "dirname of bare name is dot")
        (fs-test-assert-owned-string-eq
          (fs-api-test-fs-basename "src/app/main.tl")
          "main.tl"
          "basename is final component")
        (fs-test-assert-owned-string-eq
          (fs-api-test-fs-basename "main.tl")
          "main.tl"
          "basename of bare name is itself")
        (fs-test-assert-owned-string-eq
          (fs-api-test-fs-extension "src/main.tl")
          "tl"
          "extension after last dot")
        (fs-test-assert-owned-string-eq
          (fs-api-test-fs-extension "archive.tar.gz")
          "gz"
          "extension uses last dot")
        (fs-test-assert-owned-string-eq
          (fs-api-test-fs-extension "Makefile")
          ""
          "no dot means no extension")
        (fs-test-assert-owned-string-eq
          (fs-api-test-fs-extension ".gitignore")
          ""
          "leading-dot name has no extension")
        (fs-test-assert-owned-string-eq
          (fs-api-test-fs-path-normalize "")
          "."
          "normalize empty path to dot")
        (fs-test-assert-owned-string-eq
          (fs-api-test-fs-path-normalize ".")
          "."
          "normalize dot path")
        (fs-test-assert-owned-string-eq
          (fs-api-test-fs-path-normalize "src/./x/../compiler_load.tl")
          "src/compiler_load.tl"
          "normalize dot and parent segments")
        (fs-test-assert-owned-string-eq
          (fs-api-test-fs-path-normalize "target\\loader\\..\\dep.tl")
          "target/dep.tl"
          "normalize windows separators to slash")
        (fs-test-assert-owned-string-eq
          (fs-api-test-fs-path-normalize "src//./app\\../main.tl")
          "src/main.tl"
          "normalize repeated and mixed separators")
        (fs-test-assert-owned-string-eq
          (fs-api-test-fs-path-normalize "../pkg/lib.tl")
          "../pkg/lib.tl"
          "normalize preserves leading relative parent")
        (fs-test-assert-owned-string-eq
          (fs-api-test-fs-path-normalize "a/../../b")
          "../b"
          "normalize preserves escaping relative parent")
        (fs-test-assert-owned-string-eq
          (fs-api-test-fs-path-normalize "/a/..")
          "/"
          "normalize preserves root")
        (fs-test-assert-owned-string-eq
          (fs-api-test-fs-path-normalize "\\a\\..\\b")
          "/b"
          "normalize rooted windows separators")
        (fs-test-assert-owned-string-eq
          (fs-api-test-fs-path-normalize "C:\\tmp\\..\\file.tl")
          "C:/file.tl"
          "normalize drive absolute path")
        (fs-test-assert-bool-eq
          (fs-api-test-fs-path-absolute? "/root")
          true
          "slash-rooted path is absolute")
        (fs-test-assert-bool-eq
          (fs-api-test-fs-path-absolute? "\\root")
          true
          "backslash-rooted path is absolute")
        (fs-test-assert-bool-eq
          (fs-api-test-fs-path-absolute? "C:/root")
          true
          "drive slash path is absolute")
        (fs-test-assert-bool-eq
          (fs-api-test-fs-path-absolute? "C:\\root")
          true
          "drive backslash path is absolute")
        (fs-test-assert-bool-eq
          (fs-api-test-fs-path-absolute? "C:root")
          false
          "drive-relative path is not absolute")
        (fs-test-assert-bool-eq
          (fs-api-test-fs-path-absolute? "src/main.tl")
          false
          "relative path is not absolute")
        (fs-test-assert-bool-eq
          (fs-api-test-fs-path-safe-relative? "src/main.tl")
          true
          "normal relative path is safe")
        (fs-test-assert-bool-eq
          (fs-api-test-fs-path-safe-relative? "src//./lib/../main.tl")
          true
          "normalizing relative path below root is safe")
        (fs-test-assert-bool-eq
          (fs-api-test-fs-path-safe-relative? "")
          false
          "empty path is not a safe suffix")
        (fs-test-assert-bool-eq
          (fs-api-test-fs-path-safe-relative? ".")
          false
          "dot path is not a safe suffix")
        (fs-test-assert-bool-eq
          (fs-api-test-fs-path-safe-relative? "..")
          false
          "parent path is not a safe suffix")
        (fs-test-assert-bool-eq
          (fs-api-test-fs-path-safe-relative? "../escape.tl")
          false
          "leading parent traversal is not safe")
        (fs-test-assert-bool-eq
          (fs-api-test-fs-path-safe-relative? "a/../../escape.tl")
          false
          "normalized parent traversal is not safe")
        (fs-test-assert-bool-eq
          (fs-api-test-fs-path-safe-relative? "/abs.tl")
          false
          "rooted path is not a safe suffix")
        (fs-test-assert-bool-eq
          (fs-api-test-fs-path-safe-relative? "C:/abs.tl")
          false
          "drive absolute path is not a safe suffix")
        (fs-test-assert-bool-eq
          (fs-api-test-fs-path-safe-relative? "C:relative.tl")
          false
          "drive-relative path is not a safe suffix")
        (fs-test-assert-current-dir-api)
        (if (stdlib.fs.windows?)
          (begin
            (fs-test-assert-created-temp-dir)
            (let
              [dir : String
                (fs-test-expect-ok-string
                  (fs-api-test-try-create-temp-dir "typelisp fs mkdir test")
                  "create temp dir mkdir: ")]
              [dir-d : String
                (fs-test-expect-ok-string
                  (fs-api-test-try-create-temp-dir "typelisp fs read dir test")
                  "create temp dir read dir: ")]
              [file-a : String
                (fs-api-test-fs-path-join dir "artifact with space.s")]
              (fs-test-assert-mkdir-if-missing dir true)
              (fs-test-assert-file-kind-directory
                dir
                "windows temp dir is directory")
              (fs-test-assert-file-metadata-directory
                dir
                "windows temp dir metadata is directory")
              (fs-test-assert-runtime-metadata-directory
                dir
                "windows runtime metadata dir")
              (fs-test-assert-ok-unit
                (fs-api-test-try-write-file file-a "assembly")
                "windows write temp artifact: ")
              (fs-test-assert-file-kind-regular
                file-a
                "windows temp artifact is regular")
              (fs-test-assert-file-metadata-regular-size
                file-a
                8
                "windows temp artifact metadata size")
              (fs-test-assert-runtime-metadata-regular
                file-a
                8
                "windows runtime metadata file")
              (fs-test-assert-file-kind-not-found
                (fs-api-test-fs-path-join dir "missing artifact.s")
                "windows missing file kind is not found")
              (fs-test-assert-file-metadata-not-found
                (fs-api-test-fs-path-join dir "missing artifact.s")
                "windows missing file metadata is not found")
              (fs-test-assert-runtime-metadata-not-found
                (fs-api-test-fs-path-join dir "missing artifact.s")
                "windows runtime metadata missing")
              (fs-test-assert-err-unit
                (fs-api-test-try-remove-file-if-exists dir)
                "windows remove-file-if-exists on a directory is an error")
              (fs-test-assert-err-unit
                (fs-api-test-try-remove-dir-if-exists dir)
                "windows remove-dir-if-exists on a non-empty directory is an error")
              (fs-test-assert-ok-unit
                (fs-api-test-try-remove-file file-a)
                "windows remove temp artifact: ")
              (fs-test-assert-read-dir-api dir-d)
              (fs-test-assert-ok-unit
                (fs-api-test-try-remove-dir dir-d)
                "windows cleanup read-dir temp dir: ")
              (fs-test-assert-ok-unit
                (fs-api-test-try-remove-dir dir)
                "windows cleanup mkdir temp dir: "))
            (fs-test-assert-windows-rename-api)
            (fs-test-assert-file-kind-invalid
              ""
              "windows empty file-kind path invalid")
            (fs-test-assert-file-metadata-invalid
              ""
              "windows empty metadata path invalid")
            42)
          (let
            [dir-a : String
              (fs-test-expect-ok-string
                (fs-api-test-try-create-temp-dir "typelisp fs test")
                "create temp dir a: ")]
            [dir-b : String
              (fs-test-expect-ok-string
                (fs-api-test-try-create-temp-dir "typelisp fs test")
                "create temp dir b: ")]
            [dir-c : String
              (fs-test-expect-ok-string
                (fs-api-test-try-create-temp-dir "typelisp fs rename test")
                "create temp dir c: ")]
            [dir-d : String
              (fs-test-expect-ok-string
                (fs-api-test-try-create-temp-dir "typelisp fs read dir test")
                "create temp dir d: ")]
            [file-a : String
              (fs-api-test-fs-path-join dir-a "artifact with space.s")]
            [file-b : String (fs-api-test-fs-path-join dir-b "cleanup.obj")]
            (fs-test-assert-true
              (not (string.eq dir-a dir-b))
              "temp directories are unique")
            (fs-test-assert-exists dir-a true "temp dir a exists")
            (fs-test-assert-exists dir-b true "temp dir b exists")
            (fs-test-assert-file-kind-directory dir-a "temp dir a is directory")
            (fs-test-assert-file-metadata-directory
              dir-a
              "temp dir a metadata is directory")
            (fs-test-assert-runtime-metadata-directory
              dir-a
              "runtime metadata dir")
            (fs-test-assert-ok-unit
              (fs-api-test-try-write-file file-a "assembly")
              "write temp artifact a: ")
            (fs-test-assert-ok-unit
              (fs-api-test-try-write-file file-b "object")
              "write temp artifact b: ")
            (fs-test-assert-mkdir-if-missing dir-a true)
            (fs-test-assert-exists file-a true "temp artifact a exists")
            (fs-test-assert-file-kind-regular
              file-a
              "temp artifact a is regular")
            (fs-test-assert-file-metadata-regular-size
              file-a
              8
              "temp artifact a metadata size")
            (fs-test-assert-runtime-metadata-regular
              file-a
              8
              "runtime metadata file")
            (fs-test-assert-file-kind-not-found
              (fs-api-test-fs-path-join dir-a "missing artifact.s")
              "missing file kind is not found")
            (fs-test-assert-file-metadata-not-found
              (fs-api-test-fs-path-join dir-a "missing artifact.s")
              "missing file metadata is not found")
            (fs-test-assert-runtime-metadata-not-found
              (fs-api-test-fs-path-join dir-a "missing artifact.s")
              "runtime metadata missing")
            (fs-test-assert-err-unit
              (fs-api-test-try-remove-file-if-exists dir-a)
              "remove-file-if-exists on a directory is an error")
            (fs-test-assert-err-unit
              (fs-api-test-try-remove-dir-if-exists dir-a)
              "remove-dir-if-exists on a non-empty directory is an error")
            (fs-test-assert-ok-unit
              (fs-api-test-try-remove-file file-a)
              "remove temp artifact a: ")
            (fs-test-assert-exists file-a false "temp artifact a removed")
            (fs-test-assert-ok-unit
              (fs-api-test-try-remove-dir dir-a)
              "remove temp dir a: ")
            (fs-test-assert-exists dir-a false "temp dir a removed")
            (fs-test-assert-ok-unit
              (fs-api-test-try-remove-file-if-exists file-b)
              "cleanup temp artifact b: ")
            (fs-test-assert-ok-unit
              (fs-api-test-try-remove-file-if-exists file-b)
              "cleanup missing temp artifact b: ")
            (fs-test-assert-ok-unit
              (fs-api-test-try-remove-dir-if-exists dir-b)
              "cleanup temp dir b: ")
            (fs-test-assert-ok-unit
              (fs-api-test-try-remove-dir-if-exists dir-b)
              "cleanup missing temp dir b: ")
            (fs-test-assert-invalid-temp-dir)
            (fs-test-assert-created-temp-dir-in)
            (fs-test-assert-file-kind-invalid "" "empty file-kind path invalid")
            (fs-test-assert-file-metadata-invalid
              ""
              "empty metadata path invalid")
            (fs-test-assert-linux-rename-api dir-c)
            (fs-test-assert-ok-unit
              (fs-api-test-try-remove-dir dir-c)
              "cleanup rename temp dir: ")
            (fs-test-assert-read-dir-api dir-d)
            (fs-test-assert-ok-unit
              (fs-api-test-try-remove-dir dir-d)
              "cleanup read-dir temp dir: ")
            42))))))