;# File I/O utility library for TypeLisp.
;#
;# Provides file, argv, panic, and stdio helpers through direct extern bindings
;# to platform FFI symbols plus low-level language forms for argv and raw bytes.
;#
;# Public platform-facing functions such as the `print` / `println` and
;# `eprint` / `eprintln`
;# format macros, `panic`, `arg`,
;# `read-file`, `write-file`, file-handle status helpers, and stdin/stdout
;# helpers are stdlib definitions in this module. Programs must import this module
;# to use them.
;#
;# Use `print` / `eprint` to write formatted values without a newline and their
;# `*ln` siblings to append exactly one newline. `print-format` is a migration
;# alias for `print`. Use `stdout-write` for borrowed raw bytes.
;#
;# The `try-*` helpers return explicit monomorphic result enums. Host errors
;# are reported through status-code primitives and mapped into `IoError`.
;#
;# Usage: `(import stdlib.io)`
;#
;# ```typelisp
;# (import stdlib.io)
;# (define fallback : io.ResultIoBytes
;#   (let [path : String "missing-file-for-docs.txt"] (io.try-read-file (& path))))
;# ```
;#
;# ```typelisp
;# (import stdlib.io)
;# (define empty-read : io.StdinRead (io.stdin-read-bytes 0))
;# ```
;#
;# ```typelisp run
;# ;; doctest-exit: 0
;# ;; doctest-stdout: literal:hello from io\n
;# (import stdlib.io)
;# (import stdlib.byte_buf)
;# (define (main) : i64
;#   (begin
;#     (let
;#       [text : String "hello from io\n"]
;#       [bytes : (& text bytes) (byte_buf.str-as-bytes (& text))]
;#       (io.stdout-write bytes))
;#     0))
;# ```
(import stdlib.atomic)
(import stdlib.byte_buf)
(import stdlib.comptime)
(import stdlib.format)
(import stdlib.format_writer_core)
(import stdlib.io_core)
(import stdlib.math)
(import stdlib.str_cat)
(import stdlib.string)
(cfg test (import stdlib.test))

;: Windows kernel32 bindings backing the file-IO primitives.
;: These replace the former backend-emitted `_open`/`_read`/`_write`/`_close`/
;: `_lseeki64`/`_access` CRT-ABI shims: the TypeLisp bodies below call kernel32
;: directly, mirroring how the Linux side issues raw syscalls.
(cfg
  windows
  (extern (io-win-get-std-handle [arg0 : i32]) : i64 (:symbol "GetStdHandle")))

(cfg
  windows
  (unsafe
    (extern (io-win-write-file
      [arg0 : i64]
      [arg1 : (Ptr u8)]
      [arg2 : i32]
      [arg3 : (MutPtr i32)]
      [arg4 : i64]) : i32 (:symbol "WriteFile"))))

(cfg
  windows
  (unsafe
    (extern (io-win-read-file
      [arg0 : i64]
      [arg1 : (MutPtr u8)]
      [arg2 : i32]
      [arg3 : (MutPtr i32)]
      [arg4 : i64]) : i32 (:symbol "ReadFile"))))

(cfg
  windows
  (unsafe
    (extern (io-win-create-file
      [arg0 : (Ptr u16)]
      [arg1 : i64]
      [arg2 : i64]
      [arg3 : i64]
      [arg4 : i64]
      [arg5 : i64]
      [arg6 : i64]) : i64 (:symbol "CreateFileW"))))

(cfg
  windows
  (extern (io-win-are-file-apis-ansi) : i32 (:symbol "AreFileApisANSI")))

(cfg
  windows
  (unsafe
    (extern (io-win-multi-byte-to-wide-char
      [codepage : u32]
      [flags : u32]
      [path : (Ptr u8)]
      [path-length : i32]
      [wide : (MutPtr u16)]
      [capacity : i32]) : i32 (:symbol "MultiByteToWideChar"))))

(cfg
  windows
  (unsafe
    (extern (io-win-get-full-path-name
      [path : (Ptr u16)]
      [capacity : u32]
      [full-path : (MutPtr u16)]
      [file-part : (MutPtr (Ptr u16))]) : u32 (:symbol "GetFullPathNameW"))))

(cfg
  windows
  (unsafe
    (extern (io-win-close-handle [arg0 : i64]) : i32 (:symbol "CloseHandle"))))

(cfg
  windows
  (unsafe
    (extern (io-win-flush-file-buffers [arg0 : i64]) : i32 (:symbol "FlushFileBuffers"))))

(cfg
  windows
  (unsafe
    (extern (io-win-set-file-pointer-ex
      [arg0 : i64]
      [arg1 : i64]
      [arg2 : (MutPtr i64)]
      [arg3 : i32]) : i32 (:symbol "SetFilePointerEx"))))

(cfg
  windows
  (unsafe
    (extern (io-win-get-file-attributes [arg0 : (Ptr u8)]) : i32 (:symbol "GetFileAttributesA"))))

(cfg
  windows
  (unsafe
    (extern (io-win-get-file-attributes-wide [arg0 : (Ptr u16)]) : i32 (:symbol "GetFileAttributesW"))))

(cfg windows (extern (io-win-get-last-error) : i32 (:symbol "GetLastError")))

;: Map fd 0/1/2 to stdin/stdout/stderr. Windows file HANDLEs have 32
;: significant bits. Sign-extend the i32 representation for the Win64 ABI.
(cfg
  windows
  (define (io-windows-fd-handle [fd : i32]) : i64
    (cond
      [(= fd (cast 0 : i32)) (io-win-get-std-handle (cast -10 : i32))]
      [(= fd (cast 1 : i32)) (io-win-get-std-handle (cast -11 : i32))]
      [(= fd (cast 2 : i32)) (io-win-get-std-handle (cast -12 : i32))]
      [else (cast fd : i64)])))

(cfg
  windows
  (define (io-windows-error-status [code : i64]) : i64
    (cond
      [(or (= code 80) (= code 183)) 17]
      [(= code 5) 13]
      [(or (= code 2) (= code 3)) 2]
      [else code])))

;: Windows `_write` replacement via WriteFile; returns bytes written or -1.
(cfg
  windows
  (unsafe
    (define (io-windows-write [fd : i32] [buf : (Ptr u8)] [count : i32]) : i32
      (let
        [handle : i64 (io-windows-fd-handle fd)]
        [written : (__tl_dyn-array i32) (__tl_make-array i32 1)]
        [ok : i32
          (unsafe
            (io-win-write-file
              handle
              buf
              count
              (ptr-cast (__tl_array-data written) : (MutPtr i32))
              0))]
        (if (= ok (cast 0 : i32))
          (begin
            (set-error-code
              (io-windows-error-status (cast (io-win-get-last-error) : i64)))
            (cast -1 : i32))
          (array-ref written 0))))))

;: Windows `_read` replacement via ReadFile; a broken pipe (error 109) is EOF.
(cfg
  windows
  (unsafe
    (define (io-windows-read [fd : i32] [buf : (MutPtr u8)] [count : i32]) : i32
      (let
        [handle : i64 (io-windows-fd-handle fd)]
        [nread : (__tl_dyn-array i32) (__tl_make-array i32 1)]
        [ok : i32
          (unsafe
            (io-win-read-file
              handle
              buf
              count
              (ptr-cast (__tl_array-data nread) : (MutPtr i32))
              0))]
        (if (= ok (cast 0 : i32))
          (let
            [code : i64 (cast (io-win-get-last-error) : i64)]
            (if (= code 109)
              (cast 0 : i32)
              (begin
                (set-error-code (io-windows-error-status code))
                (cast -1 : i32))))
          (array-ref nread 0))))))

;: Preserve standard handles. For a file, report the CloseHandle outcome.
(cfg
  windows
  (unsafe
    (define (io-windows-close [fd : i32]) : i32
      (if (<= (cast fd : u32) (cast 2 : u32))
        (cast 0 : i32)
        (if (=
          (unsafe
            (io-win-close-handle (cast fd : i64)))
          (cast 0 : i32))
          (begin
            (set-error-code
              (io-windows-error-status (cast (io-win-get-last-error) : i64)))
            (cast -1 : i32))
          (cast 0 : i32))))))

;: Windows `_lseeki64` replacement via SetFilePointerEx; returns offset or -1.
(cfg
  windows
  (unsafe
    (define (io-windows-lseek [fd : i32] [offset : i64] [whence : i32]) : i64
      (let
        [handle : i64 (io-windows-fd-handle fd)]
        [newpos : (__tl_dyn-array i64) (__tl_make-array i64 1)]
        [ok : i32
          (unsafe
            (io-win-set-file-pointer-ex
              handle
              offset
              (ptr-cast (__tl_array-data newpos) : (MutPtr i64))
              whence))]
        (if (= ok (cast 0 : i32))
          (begin
            (set-error-code
              (io-windows-error-status (cast (io-win-get-last-error) : i64)))
            -1)
          (array-ref newpos 0))))))

;: Code page the narrow Windows file APIs use for path bytes: CP_ACP (0)
;: unless the process switched them to CP_OEMCP (1).
(cfg
  windows
  (define (windows-file-api-codepage) : u32
    (cast
      (if (= (io-win-are-file-apis-ansi) 0)
        1
        0)
      : u32)))

;: Longest Win32 extended-length path in UTF-16 units, including the NUL.
(cfg
  windows
  (define windows-extended-path-max-units : i64
    32767))

;: Return true when `units` UTF-16 units of `wide` start with `\\?\` or `\\.\`.
(cfg
  windows
  (define (windows-device-path? [wide : (& (__tl_dyn-array u16))] [units : i64]) : bool
    (and
      (>= units 4)
      (= (array-ref wide 0) (cast 92 : u16))
      (= (array-ref wide 1) (cast 92 : u16))
      (or
        (= (array-ref wide 2) (cast 63 : u16))
        (= (array-ref wide 2) (cast 46 : u16)))
      (= (array-ref wide 3) (cast 92 : u16)))))

;: Return an empty path after setting the thread's last-error code to `code`.
(cfg
  windows
  (define (windows-extended-path-error [code : i32]) : (__tl_dyn-array u16)
    (io-win-set-last-error code)
    (__tl_make-array u16 0)))

;: Convert the NUL-terminated `path`, in the file-API code page, into the
;: NUL-terminated UTF-16 extended-length form the wide file APIs accept past
;: MAX_PATH. A relative or drive path resolves against the current directory
;: and gains `\\?\`; a UNC path becomes `\\?\UNC\server\share`. A `\\?\` or
;: `\\.\` path, and the empty path, keep their text. Failure returns an empty
;: array with the thread's last-error code set, so callers report it as the
;: failure of the wide call they skip.
(cfg
  windows
  (unsafe
    (define (windows-extended-path [path : (Ptr u8)]) : (__tl_dyn-array u16)
      (unsafe
        (let
          [codepage : u32 (windows-file-api-codepage)]
          [no-wide : (MutPtr u16) (int->ptr (cast 0 : u64) : (MutPtr u16))]
          [no-part : (MutPtr (Ptr u16))
            (int->ptr (cast 0 : u64) : (MutPtr (Ptr u16)))]
          ;; MB_ERR_INVALID_CHARS rejects malformed input; -1 counts the NUL.
          [units : i64
            (cast
              (io-win-multi-byte-to-wide-char
                codepage
                (cast 8 : u32)
                path
                -1
                no-wide
                0)
              : i64)]
          (when (= units 0) (return (__tl_make-array u16 0)))
          (when
            (> units windows-extended-path-max-units)
            (return (windows-extended-path-error (cast 206 : i32))))
          (let
            [wide : (__tl_dyn-array u16) (__tl_make-array u16 units)]
            (when
              (!=
                (cast
                  (io-win-multi-byte-to-wide-char
                    codepage
                    (cast 8 : u32)
                    path
                    -1
                    (__tl_array-data wide)
                    (cast units : i32))
                  : i64)
                units)
              (return (__tl_make-array u16 0)))
            (when
              (or (= units 1) (windows-device-path? (& wide) (- units 1)))
              (return wide))
            (let
              [source : (Ptr u16) (ptr-cast (__tl_array-data wide) : (Ptr u16))]
              [capacity : i64
                (cast
                  (io-win-get-full-path-name source 0 no-wide no-part)
                  : i64)]
              (when (= capacity 0) (return (__tl_make-array u16 0)))
              (let
                [full : (__tl_dyn-array u16) (__tl_make-array u16 capacity)]
                [full-units : i64
                  (cast
                    (io-win-get-full-path-name
                      source
                      (cast capacity : u32)
                      (__tl_array-data full)
                      no-part)
                    : i64)]
                (when (= full-units 0) (return (__tl_make-array u16 0)))
                ;; The current directory can change between the two calls.
                (when
                  (>= full-units capacity)
                  (return (windows-extended-path-error (cast 206 : i32))))
                ;; A resolved `\\?\` or `\\.\` path keeps its text; the copy below
                ;; still trims `full` to its NUL-terminated length.
                (let
                  [device : bool (windows-device-path? (& full) full-units)]
                  [unc : bool
                    (and
                      (not device)
                      (>= full-units 2)
                      (= (array-ref full 0) (cast 92 : u16))
                      (= (array-ref full 1) (cast 92 : u16)))]
                  [prefix : (Array u16 8) (array 92 92 63 92 85 78 67 92)]
                  [prefix-units : i64 (cond [device 0] [unc 8] [else 4])]
                  [skip : i64
                    (if unc
                      2
                      0)]
                  [total : i64 (+ prefix-units (- full-units skip) 1)]
                  (when
                    (> total windows-extended-path-max-units)
                    (return (windows-extended-path-error (cast 206 : i32))))
                  (let
                    [out : (__tl_dyn-array u16) (__tl_make-array u16 total)]
                    [i : i64 0]
                    (while (< i prefix-units)
                      (set! (array-ref out i) (array-ref prefix i))
                      (+= i 1))
                    (set! i skip)
                    (while (< i full-units)
                      (set!
                        (array-ref out (- (+ prefix-units i) skip))
                        (array-ref full i))
                      (+= i 1))
                    (set! (array-ref out (- total 1)) (cast 0 : u16))
                    out))))))))))

;: CreateFileW on the extended-length form of the narrow `path`. Returns
;: INVALID_HANDLE_VALUE (-1) with the last-error code set on failure.
(cfg
  windows
  (unsafe
    (define (windows-create-file
      [path : (Ptr u8)]
      [access : i64]
      [share : i64]
      [security : i64]
      [disposition : i64]
      [flags : i64]
      [template : i64]) : i64
      (let
        [wide : (__tl_dyn-array u16)
          (unsafe
            (windows-extended-path path))]
        (if (= (array-length wide) 0)
          -1
          (unsafe
            (io-win-create-file
              (unsafe
                (ptr-cast (__tl_array-data wide) : (Ptr u16)))
              access
              share
              security
              disposition
              flags
              template)))))))

;: Windows `_open` replacement via CreateFileW, translating the POSIX-style
;: open flags (O_APPEND/O_RDWR/O_WRONLY, O_CREAT/O_TRUNC) into the kernel32
;: desired-access and creation-disposition the former shim used. `mode` is
;: unused (files are created with FILE_ATTRIBUTE_NORMAL), matching the shim.
;: Every open shares read, write and delete access (`0x7`, as the file-lock
;: open does) so a handle that antivirus, the indexer or a pending delete holds
;: with DELETE access does not reject the open with a sharing violation.
(cfg
  windows
  (unsafe
    (define (io-windows-open [path : (Ptr u8)] [flags : i32] [_mode : i32]) : i32
      (let
        [f : i64 (cast flags : i64)]
        [access : i64
          (if (= (bit-and f 0x8) 0)
            (if (= (bit-and f 0x2) 0)
              (if (= (bit-and f 0x1) 0)
                0x80000000
                0x40000000)
              0xc0000000)
            0x4)]
        [disp : i64
          (cond
            [(not (= (bit-and f 0x400) 0)) 1]
            [(= (bit-and f 0x100) 0)
              (if (= (bit-and f 0x200) 0)
                3
                5)]
            [(= (bit-and f 0x200) 0) 4]
            [else 2])]
        [handle : i64
          (unsafe
            (windows-create-file path access 0x7 0 disp 0x80 0))]
        (if (= handle -1)
          (begin
            (set-error-code
              (io-windows-error-status (cast (io-win-get-last-error) : i64)))
            (cast -1 : i32))
          (cast handle : i32))))))

;: Windows write-handle flush via FlushFileBuffers.
(cfg
  windows
  (unsafe
    (define (io-windows-flush [fd : i32]) : i32
      (if (=
        (unsafe
          (io-win-flush-file-buffers (io-windows-fd-handle fd)))
        (cast 0 : i32))
        (begin
          (set-error-code (cast (io-win-get-last-error) : i64))
          (cast -1 : i32))
        (cast 0 : i32)))))

;: Windows `_access` replacement via a GetFileAttributesW existence probe.
(cfg
  windows
  (unsafe
    (define (io-windows-access [path : (Ptr u8)] [_mode : i32]) : i32
      (if (let
        [wide : (__tl_dyn-array u16)
          (unsafe
            (windows-extended-path path))]
        (or
          (= (array-length wide) 0)
          (=
            (unsafe
              (io-win-get-file-attributes-wide
                (unsafe
                  (ptr-cast (__tl_array-data wide) : (Ptr u16)))))
            (cast -1 : i32))))
        (begin
          (set-error-code (cast (io-win-get-last-error) : i64))
          (cast -1 : i32))
        (cast 0 : i32)))))

;: Windows process exit via kernel32 ExitProcess; never returns. Replaces the
;: former backend `exit` CRT-ABI shim.
(cfg
  windows
  (extern (io-win-exit-process [arg0 : i32]) : never (:symbol "ExitProcess")))

(cfg
  windows
  (define (io-windows-exit [code : i32]) : never
    (io-win-exit-process code)))

;: Sticky EOF state for stdin chunk reads: 1 at EOF, else 0.
(define io-stdin-eof-state : atomic.AtomicI64Buffer
  (atomic.i64-buffer 1))

;: Copy `text` into NUL-terminated private storage for C library calls.
(define (c-string [text : (& text str)]) : (__tl_dyn-array u8)
  (let
    [n : i64 (string-length text)]
    [buf : (__tl_dyn-array u8) (__tl_make-array u8 (+ n 1))]
    (unsafe
      (string.str-copy-bytes-into (string-data text) (__tl_array-data buf) 0 n))
    (set! (array-ref buf n) (cast '\0' : u8))
    buf))

;: Return a mutable pointer to a dynamic array's private byte storage.
;: This is a macro so the low-level array-data operation reads the caller's
;: place without transferring ownership of the array header.
(defmacro (array-ptr [buf : comptime.Expr]) : (MutPtr u8)
  `(unsafe
    (__tl_array-data ,buf)))

;: Return a const pointer to a dynamic array's private byte storage.
(defmacro (array-const-ptr [buf : comptime.Expr]) : (Ptr u8)
  `(unsafe
    (ptr-cast (__tl_array-data ,buf) : (Ptr u8))))

;: Return a const pointer to a String's byte storage.
(define (string-const-ptr [text : (& text str)]) : (Ptr u8)
  (unsafe
    (string-data text)))

;: Raw host-boundary contract: C-string pointers must name live NUL-terminated
;: storage; data pointers and counts must describe live readable or writable
;: ranges; integer descriptors and handles must name resources owned by the
;: caller for the requested operation. Declarations carrying those obligations
;: are unsafe. Safe path, borrowed-bytes, stdio, and FileHandle wrappers below
;: establish their storage extents and resource state before entering unsafe.
;: Copy a caller-proven live NUL-terminated C string into an owned String.
(unsafe
  (define (copy-c-string [ptr : (Ptr u8)]) : String
    (let
      [n : i64
        (unsafe
          (c-string-length ptr))]
      [buf : (__tl_dyn-array u8) (__tl_make-array u8 n)]
      [i : i64 0]
      (begin
        (while (< i n)
          (begin
            (set!
              (array-ref buf i)
              (unsafe
                (ptr-read (ptr-offset ptr i))))
            (set! i (+ i 1))))
        (unsafe
          (string-from-bytes (array-const-ptr buf) n))))))

;: Return the byte length of a NUL-terminated C string.
(unsafe
  (define (c-string-length [ptr : (Ptr u8)]) : i64
    (let
      [n : i64 0]
      [done : bool false]
      (begin
        (while (not done)
          (if (=
            (cast
              (unsafe
                (ptr-read (ptr-offset ptr n)))
              : i64)
            0)
            (set! done true)
            (set! n (+ n 1))))
        n))))

(cfg
  (not windows)
  (unsafe
    (extern (io-linux-error-word) : (MutPtr i64) (:symbol "tl_thread_local_word_addr"))))

(cfg windows (extern (io-win-tls-alloc) : u32 (:symbol "TlsAlloc")))

;; Win64 TLS values are pointer-sized. The slot carries an opaque i64,
;; so these bindings preserve the value's bits without dereferencing it.
(cfg
  windows
  (unsafe
    (extern (io-win-tls-get [index : u32]) : i64 (:symbol "TlsGetValue"))))

(cfg
  windows
  (unsafe
    (extern (io-win-tls-set [index : u32] [value : i64]) : i32 (:symbol "TlsSetValue"))))

(cfg
  windows
  (extern (io-win-set-last-error [code : i32]) : unit (:symbol "SetLastError")))

;; Zero means unused, -1 means a writer is allocating, and a positive
;; value is the zero-extended DWORD index plus one. A fresh thread's value is zero.
;; The element lives in writable static storage. Atomics address the element,
;; so the global pointer cell stays private and there is no startup initializer.
(cfg
  windows
  (define io-windows-error-index : (Array i64 1)
    (array 0)))

(cfg
  windows
  (define (io-windows-published-error-index [index : u32]) : i64
    (+ (cast index : i64) 1)))

;; Only the first writer allocates a process-lifetime slot. This also works
;; when io is linked from a prebuilt archive without an io startup wrapper.
(cfg
  windows
  (define (io-windows-error-index-for-write) : u32
    (let
      [slot : (MutPtr i64)
        (unsafe
          (ptr-addr-of (array-ref io-windows-error-index 0)))]
      [state : i64
        (unsafe
          (atomic-load slot))]
      (when
        (and
          (= state 0)
          (=
            (unsafe
              (atomic-cas! slot 0 -1))
            0))
        (let
          [index : u32 (io-win-tls-alloc)]
          (when
            (= index (cast 4294967295 : u32))
            (io-win-exit-process (cast 1 : i32)))
          (unsafe
            (atomic-store! slot (io-windows-published-error-index index)))
          (return index)))
      (while (<= state 0)
        (set!
          state
          (unsafe
            (atomic-load slot))))
      (cast (- state 1) : u32))))

;: Store the calling thread's private errno-style status.
(define (set-error-code [code : i64]) : unit
  (cfg
    windows
    (let
      [saved : i32 (io-win-get-last-error)]
      [index : u32 (io-windows-error-index-for-write)]
      (when
        (=
          (unsafe
            (io-win-tls-set index code))
          (cast 0 : i32))
        (io-win-exit-process (cast 1 : i32)))
      (io-win-set-last-error saved))
    (unsafe
      (ptr-write! (io-linux-error-word) code))))

;: Return the calling thread's private errno-style status, initially zero.
(define (last-error-code) : i64
  (cfg
    windows
    (let
      [state : i64
        (unsafe
          (atomic-load (ptr-addr-of (array-ref io-windows-error-index 0))))]
      (when (<= state 0) (return 0))
      (let
        [saved : i32 (io-win-get-last-error)]
        [value : i64
          (unsafe
            (io-win-tls-get (cast (- state 1) : u32)))]
        ;; TlsGetValue clears last-error on success, including a zero value.
        (when
          (and (= value 0) (!= (io-win-get-last-error) (cast 0 : i32)))
          (io-win-exit-process (cast 1 : i32)))
        (io-win-set-last-error saved)
        value))
    (unsafe
      (ptr-read (ptr-cast (io-linux-error-word) : (Ptr i64))))))

;: Translate a raw Linux syscall return into libc `-1` + `errno` semantics.
;: Syscalls report errors as a small negative `-errno` in `[-4095, -1]`; the
;: stdlib reads the private error slot through `last-error-code`, so failures
;: are surfaced by storing `errno` and returning `-1`, matching the former asm
;: shim.
(define (linux-syscall-status [result : i64]) : i64
  (if (and (>= result -4095) (< result 0))
    (begin
      (set-error-code (- 0 result))
      -1)
    result))

;: Convert a read-only byte pointer into an integer syscall argument.
(unsafe
  (define (linux-ptr-arg [ptr : (Ptr u8)]) : i64
    (unsafe
      (cast (ptr->int ptr) : i64))))

;; The syscall wrappers return nonnegative results directly. Keep the full
;; errno range check and the TLS write on the negative-result path.
;: Linux `open` via the `openat`-style `open` syscall (number 2).
(unsafe
  ;; lint-allow: unused-variable -- Linux-only syscall parameter
  (define (linux-syscall-open [path : (Ptr u8)] [flags : i64] [mode : i64]) : i64
    (cfg
      windows
      -1
      (let
        [result : i64
          (unsafe
            (syscall 2 (linux-ptr-arg path) flags mode))]
        (if (< result 0)
          (linux-syscall-status result)
          result)))))

;: Linux `read` via the `read` syscall (number 0).
(unsafe
  ;; lint-allow: unused-variable -- Linux-only syscall parameter
  (define (linux-syscall-read [fd : i64] [buf : (MutPtr u8)] [count : i64]) : i64
    (cfg
      windows
      -1
      (let
        [result : i64
          (unsafe
            (syscall
              0
              fd
              (linux-ptr-arg
                (unsafe
                  (ptr-cast buf : (Ptr u8))))
              count))]
        (if (< result 0)
          (linux-syscall-status result)
          result)))))

;: Linux `write` via the `write` syscall (number 1).
(unsafe
  ;; lint-allow: unused-variable -- Linux-only syscall parameter
  (define (linux-syscall-write [fd : i64] [buf : (Ptr u8)] [count : i64]) : i64
    (cfg
      windows
      -1
      (let
        [result : i64
          (unsafe
            (syscall 1 fd (linux-ptr-arg buf) count))]
        (if (< result 0)
          (linux-syscall-status result)
          result)))))

;: Linux `close` via the `close` syscall (number 3).
(unsafe
  ;; lint-allow: unused-variable -- Linux-only syscall parameter
  (define (linux-syscall-close [fd : i64]) : i64
    (cfg
      windows
      -1
      (let
        [result : i64
          (unsafe
            (syscall 3 fd))]
        (if (< result 0)
          (linux-syscall-status result)
          result)))))

;: Linux `lseek` via the `lseek` syscall (number 8).
(unsafe
  ;; lint-allow: unused-variable -- Linux-only syscall parameter
  (define (linux-syscall-lseek [fd : i64] [offset : i64] [whence : i64]) : i64
    (cfg
      windows
      -1
      (let
        [result : i64
          (unsafe
            (syscall 8 fd offset whence))]
        (if (< result 0)
          (linux-syscall-status result)
          result)))))

;: Linux `fsync` via syscall number 74.
(unsafe
  ;; lint-allow: unused-variable -- Linux-only syscall parameter
  (define (linux-syscall-fsync [fd : i64]) : i64
    (cfg
      windows
      -1
      (let
        [result : i64
          (unsafe
            (syscall 74 fd))]
        (if (< result 0)
          (linux-syscall-status result)
          result)))))

;: Linux `access` via the `access` syscall (number 21).
(unsafe
  ;; lint-allow: unused-variable -- Linux-only syscall parameter
  (define (linux-syscall-access [path : (Ptr u8)] [mode : i64]) : i64
    (cfg
      windows
      -1
      (let
        [result : i64
          (unsafe
            (syscall 21 (linux-ptr-arg path) mode))]
        (if (< result 0)
          (linux-syscall-status result)
          result)))))

;: Linux process exit via the `exit_group` syscall (number 231); never returns.
;: The tail call is unreachable at runtime (the syscall terminates the process)
;: and only gives the body its `never` type.
(define (linux-exit [code : i64]) : never
  (cfg
    windows
    (io-windows-exit (cast code : i32))
    (begin
      (unsafe
        (syscall 231 code))
      (linux-exit code))))

;: Dispatch a platform process exit; never returns.
(define (platform-exit [code : i64]) : never
  (cfg windows (io-windows-exit (cast code : i32)) (linux-exit code)))

;: Preserve the open failure sentinel and widen successful HANDLE bits to a
;: non-negative descriptor. Win32 operations narrow it back to the same i32.
(cfg
  windows
  (define (io-windows-open-descriptor [fd : i32]) : i64
    (if (= fd (cast -1 : i32))
      -1
      (cast (cast fd : u32) : i64))))

;: Dispatch a platform `open` call and return its file descriptor or -1 on failure.
(unsafe
  (define (platform-open [path : (Ptr u8)] [flags : i64] [mode : i64]) : i64
    (unsafe
      (cfg
        windows
        (io-windows-open-descriptor
          (io-windows-open path (cast flags : i32) (cast mode : i32)))
        (linux-syscall-open path flags mode)))))

;: Dispatch a platform `read` call and return its byte count or negative status.
(unsafe
  (define (platform-read [fd : i64] [buf : (MutPtr u8)] [count : i64]) : i64
    (unsafe
      (cfg
        windows
        (cast (io-windows-read (cast fd : i32) buf (cast count : i32)) : i64)
        (linux-syscall-read fd buf count)))))

;: Dispatch a platform `write` call and return its byte count or negative status.
(unsafe
  (define (platform-write [fd : i64] [buf : (Ptr u8)] [count : i64]) : i64
    (unsafe
      (cfg
        windows
        (cast (io-windows-write (cast fd : i32) buf (cast count : i32)) : i64)
        (linux-syscall-write fd buf count)))))

;: Dispatch a platform `close` call and return zero or negative status.
(unsafe
  (define (platform-close [fd : i64]) : i64
    (unsafe
      (cfg
        windows
        (cast (io-windows-close (cast fd : i32)) : i64)
        (linux-syscall-close fd)))))

;: Flush an open file's accepted writes to the host storage boundary.
(unsafe
  (define (platform-flush [fd : i64]) : i64
    (unsafe
      (cfg
        windows
        (cast (io-windows-flush (cast fd : i32)) : i64)
        (linux-syscall-fsync fd)))))

;: Dispatch a platform seek call and return the resulting offset or negative status.
(unsafe
  (define (platform-lseek [fd : i64] [offset : i64] [whence : i64]) : i64
    (unsafe
      (cfg
        windows
        (io-windows-lseek (cast fd : i32) offset (cast whence : i32))
        (linux-syscall-lseek fd offset whence)))))

;: Dispatch a platform existence/access probe and return zero or negative status.
(unsafe
  (define (platform-access [path : (Ptr u8)] [mode : i64]) : i64
    (unsafe
      (cfg
        windows
        (cast (io-windows-access path (cast mode : i32)) : i64)
        (linux-syscall-access path mode)))))

;: Return platform flags for opening a path read-only.
(define (open-read-flags) : i64
  (cfg windows 32768 0))

;: Return platform flags for opening a path write-only with truncation.
(define (open-write-truncate-flags) : i64
  (cfg windows 33537 577))

;: Return platform flags for opening a path write-only with append semantics.
(define (open-write-append-flags) : i64
  (cfg windows 33033 1089))

;: Return platform flags for creating a new write-only path exclusively.
(define (open-write-create-new-flags) : i64
  (cfg windows 34049 193))

;: Return platform permissions for creating files.
(define (open-mode) : i64
  384)

;: Return platform open flags for stdlib file mode `mode`.
(define (open-flags-for-mode [mode : i64]) : i64
  (cond
    [(= mode 0) (open-read-flags)]
    [(= mode 1) (open-write-truncate-flags)]
    [(= mode 2) (open-write-append-flags)]
    [else (open-write-create-new-flags)]))

;: Return `code` as a negative status value.
(define (neg-status [code : i64]) : i64
  (- 0 code))

;: Write all bytes from `data` to `fd`, returning a host status code.
(unsafe
  (define (write-all-fd-status [fd : i64] [data : (Ptr u8)] [len : i64]) : i64
    (let
      [offset : i64 0]
      [status : i64 0]
      (begin
        (while (if (= status 0)
          (< offset len)
          false)
          (let
            [written : i64
              (unsafe
                (platform-write fd (ptr-offset data offset) (- len offset)))]
            (if (< written 0)
              (set! status (last-error-code))
              (if (= written 0)
                (set! status 5)
                (set! offset (+ offset written))))))
        status))))

;: Write a whole String to `fd`, returning a host status code.
(unsafe
  (define (write-string-fd-status [fd : i64] [text : (& text str)]) : i64
    (unsafe
      (write-all-fd-status fd (string-const-ptr text) (string-length text)))))

;: Write an immutable borrowed byte view to `fd`.
(unsafe
  (define (write-bytes-fd-status [fd : i64] [contents : (& contents bytes)]) : i64
    (unsafe
      (write-all-fd-status
        fd
        (byte_buf.bytes-data contents)
        (byte_buf.bytes-length contents)))))

;: Bounded Formatter adapter for stdout; the context is intentionally unused.
(define (format-stdout-write-raw [_context : i64] [data : String]) : i64
  (unsafe
    (write-string-fd-status 1 (& data))))

;: Bounded Formatter adapter for stderr; the context is intentionally unused.
(define (format-stderr-write-raw [_context : i64] [data : String]) : i64
  (unsafe
    (write-string-fd-status 2 (& data))))

;: Consume a borrowed piece synchronously and preserve the first write error.
;: The immediate plan uses this sink only before a renderer can mutate the
;: Formatter. The caller supplies the descriptor independently of its context.
(define (format-stdio-write-piece!
  [fd : i64]
  [formatter : (&mut format.Formatter)]
  [text : (& str)]) : unit
  (when
    (if (= formatter.status 0)
      (> (string-length text) 0)
      false)
    (set!
      formatter.status
      (unsafe
        (write-string-fd-status
          (if (= fd 2)
            2
            1)
          text)))))

;: Write one borrowed format piece to stdout through the Formatter status.
(define (format-stdout-write-piece!
  [formatter : (&mut sink format.Formatter)]
  [text : (& piece str)]) : unit
  (format-stdio-write-piece! 1 formatter text))

;: Write one borrowed format piece to stderr through the Formatter status.
(define (format-stderr-write-piece!
  [formatter : (&mut sink format.Formatter)]
  [text : (& piece str)]) : unit
  (format-stdio-write-piece! 2 formatter text))

;: Write one formatted piece, treating the optional LF as a second piece.
(define (write-print-piece [fd : i64] [newline? : bool] [text : (& text str)]) : unit
  (let
    [status : i64
      (unsafe
        (write-string-fd-status fd text))]
    (if (= status 0)
      (when
        newline?
        (let
          [line : String "\n"]
          (write-print-piece fd false (& line))))
      (platform-exit 134))))

;: Format one `i64` value with default Display options and write it.
(define (write-print-signed [fd : i64] [newline? : bool] [value : i64]) : unit
  (let
    [text : String (format.format-value value 32 0 0 0 0 0 0 0 0 "")]
    (write-print-piece fd newline? (& text))))

;: Format one `u64` value with default Display options and write it.
(define (write-print-unsigned [fd : i64] [newline? : bool] [value : u64]) : unit
  (let
    [text : String (format.format-value value 32 0 0 0 0 0 0 0 0 "")]
    (write-print-piece fd newline? (& text))))

;: Format one `f64` value with default Display options and write it.
(define (write-print-f64 [fd : i64] [newline? : bool] [value : f64]) : unit
  (let
    [text : String (format.format-value value 32 0 0 0 0 0 0 0 0 "")]
    (write-print-piece fd newline? (& text))))

;: Format one `f32` value with default Display options and write it.
(define (write-print-f32 [fd : i64] [newline? : bool] [value : f32]) : unit
  (let
    [text : String (format.format-value value 32 0 0 0 0 0 0 0 0 "")]
    (write-print-piece fd newline? (& text))))

;: Format one `bool` value with default Display options and write it.
(define (write-print-bool [fd : i64] [newline? : bool] [value : bool]) : unit
  (let
    [text : String (format.format-value value 32 0 0 0 0 0 0 0 0 "")]
    (write-print-piece fd newline? (& text))))

;: Format one `char` value with default Display options and write it.
(define (write-print-char [fd : i64] [newline? : bool] [value : char]) : unit
  (let
    [text : String (format.format-value value 32 0 0 0 0 0 0 0 0 "")]
    (write-print-piece fd newline? (& text))))

;: Write one default-formatted primitive through its typed sink.
(defmacro (print-default-to-fd
  [fd : comptime.Expr]
  [newline : comptime.Expr]
  [argument : comptime.Expr]
  [fallback : comptime.Expr]) : unit
  (let
    [source-type : comptime.Expr (comptime.expr-type argument)]
    [source-kind : String (type-kind source-type)]
    [borrowed? : bool
      (if (string.eq source-kind "ref")
        true
        (string.eq source-kind "mut-ref"))]
    [kind : String
      (if borrowed?
        (type-kind (comptime.reference-element-type source-type))
        source-kind)]
    [value : comptime.Expr
      (if borrowed?
        `(deref ,argument)
        argument)]
    ;; Use the same integer widening as default Display.
    (match kind
      ["i64" `(stdlib.io.write-print-signed ,fd ,newline ,value)]
      ["i32" `(stdlib.io.write-print-signed ,fd ,newline (cast ,value : i64))]
      ["i16" `(stdlib.io.write-print-signed ,fd ,newline (cast ,value : i64))]
      ["i8" `(stdlib.io.write-print-signed ,fd ,newline (cast ,value : i64))]
      ["u64" `(stdlib.io.write-print-unsigned ,fd ,newline ,value)]
      ["u32" `(stdlib.io.write-print-unsigned ,fd ,newline (cast ,value : u64))]
      ["u16" `(stdlib.io.write-print-unsigned ,fd ,newline (cast ,value : u64))]
      ["u8" `(stdlib.io.write-print-unsigned ,fd ,newline (cast ,value : u64))]
      ["f64" `(stdlib.io.write-print-f64 ,fd ,newline ,value)]
      ["f32" `(stdlib.io.write-print-f32 ,fd ,newline ,value)]
      ["bool" `(stdlib.io.write-print-bool ,fd ,newline ,value)]
      ["char" `(stdlib.io.write-print-char ,fd ,newline ,value)]
      ["str" `(stdlib.io.write-print-piece ,fd ,newline ,argument)]
      ["string"
        (if borrowed?
          `(stdlib.io.write-print-piece ,fd ,newline ,argument)
          (let
            [name : String (comptime.syntax-name-fresh "__tl_print_text")]
            [text-ref : comptime.Expr (comptime.expr-var name)]
            (comptime.expr-shared-let-scope
              name
              argument
              `(stdlib.io.write-print-piece ,fd ,newline ,text-ref))))]
      [_ fallback])))

;: Keep named argument markers on the format parser's validation path.
(defmacro (print-positional-to-fd
  [fd : comptime.Expr]
  [newline : comptime.Expr]
  [argument : comptime.Expr]
  [fallback : comptime.Expr]) : unit
  (let
    [specialized : comptime.Expr
      `(stdlib.io.print-default-to-fd ,fd ,newline ,argument ,fallback)]
    (match argument
      [(comptime.Expr.Call callee _)
        (match callee
          [(comptime.Expr.Var name)
            (if (string.eq name "__tl_format_named_argument")
              fallback
              specialized)]
          [_ specialized])]
      [_ specialized])))

;: Select the shared stdio writer for a plain literal or default primitive.
(defmacro (print-to-fd
  [fd : comptime.Expr]
  [newline : comptime.Expr]
  [write-raw : comptime.Expr]
  [template : comptime.Expr]
  [args : comptime.Expr ...]) : unit
  `(stdlib.io.print-to-fd-resolved ,fd ,newline ,write-raw 0 0 ,template ,@args))

;: Expand the full format dispatch only when no direct stdio writer applies.
(defmacro (print-dispatch
  [write-raw : comptime.Expr]
  [writer : comptime.Expr]
  [newline : comptime.Expr]
  [template : comptime.Expr]
  [args : comptime.Expr ...]) : unit
  `(match (stdlib.format.format-dispatch-with-piece-writer
    ,template
    (__tl_format_arguments ,@args)
    0
    ,write-raw
    (if ,newline
      1
      0)
    ,writer)
    [(stdlib.format.FormatOk) unit]
    [(stdlib.format.FormatErr _) (stdlib.io.platform-exit 134)]))

;: Print like `print-to-fd` with an explicit piece writer and allocation witness.
;: When the witness is active-arena text, pieces stream through `write-piece`;
;: otherwise zero selects the owned path.
(defmacro (print-to-fd-resolved
  [fd : comptime.Expr]
  [newline : comptime.Expr]
  [raw : comptime.Expr]
  [write-piece : comptime.Expr]
  [allocation : comptime.Expr]
  [template : comptime.Expr]
  [args : comptime.Expr ...]) : unit
  (let
    [count : i64 (comptime.expr-list-length args)]
    ;; Check the caller's allocation witness even when no formatting is needed.
    [rendered-type : comptime.Expr (comptime.expr-type allocation)]
    [literal? : bool (comptime.expr-string? template)]
    [text : String
      (if literal?
        (comptime.expr-string-value template)
        "")]
    [plain? : bool
      (if literal?
        (= count 0)
        false)]
    [index : i64 0]
    [length : i64 (string.string-length text)]
    ;; Either brace requires the format parser, even without arguments.
    (while (if plain?
      (< index length)
      false)
      (let
        [byte : i64 (cast (string.string-ref text index) : i64)]
        (set!
          plain?
          (if (= byte 123)
            false
            (!= byte 125)))
        (set! index (+ index 1))))
    (if plain?
      `(let
        [__tl_print_literal : String ,template]
        (stdlib.io.write-print-piece ,fd ,newline (& __tl_print_literal)))
      (let
        [writer : comptime.Expr
          (if (string.eq (type-kind rendered-type) "region")
            write-piece
            (comptime.expr-int 0))]
        [fallback : comptime.Expr
          `(stdlib.io.print-dispatch ,raw ,writer ,newline ,template ,@args)]
        (if (if (= count 1)
          (string.eq text "{}")
          false)
          `(stdlib.io.print-positional-to-fd
            ,fd
            ,newline
            ,(comptime.expr-list-nth args 0)
            ,fallback)
          fallback)))))

;: Format a literal template directly to stdout without a combined String.
(defmacro (print [template : comptime.Expr] [args : comptime.Expr ...]) : unit
  `(stdlib.io.print-to-fd-resolved
    1
    false
    stdlib.io.format-stdout-write-raw
    stdlib.io.format-stdout-write-piece!
    (stdlib.string.int->string 0)
    ,template
    ,@args))

;: Format a literal template directly to stderr without a combined String.
(defmacro (eprint [template : comptime.Expr] [args : comptime.Expr ...]) : unit
  `(stdlib.io.print-to-fd-resolved
    2
    false
    stdlib.io.format-stderr-write-raw
    stdlib.io.format-stderr-write-piece!
    (stdlib.string.int->string 0)
    ,template
    ,@args))

;: Format an optional template and its values, then append one LF.
(defmacro (println-to-fd
  [fd : comptime.Expr]
  [write-raw : comptime.Expr]
  [operands : comptime.Expr ...]) : unit
  `(stdlib.io.println-to-fd-resolved ,fd ,write-raw 0 0 ,@operands))

;: Print like `println-to-fd` with an explicit piece writer and allocation witness.
(defmacro (println-to-fd-resolved
  [fd : comptime.Expr]
  [write-raw : comptime.Expr]
  [write-piece : comptime.Expr]
  [allocation : comptime.Expr]
  [operands : comptime.Expr ...]) : unit
  (let
    [count : i64 (comptime.expr-list-length operands)]
    (if (= count 0)
      `(stdlib.io.print-to-fd-resolved
        ,fd
        true
        ,write-raw
        ,write-piece
        ,allocation
        "")
      (let
        [template : comptime.Expr (comptime.expr-list-nth operands 0)]
        [index : i64 count]
        [args : comptime.ExprList (comptime.expr-list-empty)]
        (while (> index 1)
          (set! index (- index 1))
          (set!
            args
            (comptime.expr-list-cons
              (comptime.expr-list-nth operands index)
              args)))
        `(stdlib.io.print-to-fd-resolved
          ,fd
          true
          ,write-raw
          ,write-piece
          ,allocation
          ,template
          ,@args)))))

;: Format a literal template directly to stdout and append exactly one newline.
;:
;: The operands are an optional literal template followed by its values. With
;: no operands, `(println)` writes exactly one LF byte through the same sink.
(defmacro (println [operands : comptime.Expr ...]) : unit
  `(stdlib.io.println-to-fd-resolved
    1
    stdlib.io.format-stdout-write-raw
    stdlib.io.format-stdout-write-piece!
    (stdlib.string.int->string 0)
    ,@operands))

;: Format a literal template directly to stderr and append exactly one newline.
;:
;: The operands are an optional literal template followed by its values. With
;: no operands, `(eprintln)` writes exactly one LF byte through the same sink.
(defmacro (eprintln [operands : comptime.Expr ...]) : unit
  `(stdlib.io.println-to-fd-resolved
    2
    stdlib.io.format-stderr-write-raw
    stdlib.io.format-stderr-write-piece!
    (stdlib.string.int->string 0)
    ,@operands))

;: Migration alias for `print`; it does not materialize a combined String.
(defmacro (print-format [template : comptime.Expr] [args : comptime.Expr ...]) : unit
  `(stdlib.io.print ,template ,@args))

;: Fixed-capacity base-2^32 bignum backing the pure-TL f64 formatter.
(defstruct BigNum
  (limbs (__tl_dyn-array u64))
  (len i64))

;: Limb capacity of formatter bignum scratch buffers.
(define ftoa-cap : i64
  96)

;: Low 32-bit mask isolating a base-2^32 limb.
(define ftoa-mask32 : u64
  0xffffffff)

;: A zero-valued BigNum.
(define (bn-zero) : BigNum
  (BigNum (__tl_make-array u64 stdlib.io.ftoa-cap) 0))

;: BigNum holding the u64 value x.
(define (bn-from-u64 [x : u64]) : BigNum
  (let
    [r : BigNum (bn-zero)]
    [lo : u64 (bit-and x stdlib.io.ftoa-mask32)]
    [hi : u64 (shr x 32)]
    (begin
      (set! (array-ref r.limbs 0) lo)
      (set! (array-ref r.limbs 1) hi)
      (if (> hi (cast 0 : u64))
        (BigNum r.limbs 2)
        (if (> lo (cast 0 : u64))
          (BigNum r.limbs 1)
          (BigNum r.limbs 0))))))

;: Compare BigNums a and b; -1 if a<b, 0 if equal, 1 if a>b.
(define (bn-cmp [a : (& a BigNum)] [b : (& b BigNum)]) : i64
  (let
    [la : i64 a.len]
    [lb : i64 b.len]
    (if (> la lb)
      1
      (if (< la lb)
        -1
        (let
          [i : i64 (- la 1)]
          [res : i64 0]
          [done : bool false]
          (begin
            (while (and (not done) (>= i 0))
              (let
                [av : u64 (array-ref a.limbs i)]
                [bv : u64 (array-ref b.limbs i)]
                (begin
                  (if (> av bv)
                    (begin
                      (set! res 1)
                      (set! done true))
                    (if (< av bv)
                      (begin
                        (set! res -1)
                        (set! done true))
                      unit))
                  (set! i (- i 1)))))
            res))))))

;: Limb count of arr with high zero limbs trimmed, starting from hint.
(define (bn-norm-len [arr : (& arr (__tl_dyn-array u64))] [hint : i64]) : i64
  (let
    [i : i64 hint]
    (begin
      (while (and (> i 0) (= (array-ref arr (- i 1)) (cast 0 : u64)))
        (set! i (- i 1)))
      i)))

;: Sum of BigNums a and b.
(define (bn-add [a : (& a BigNum)] [b : (& b BigNum)]) : BigNum
  (let
    [r : (__tl_dyn-array u64) (__tl_make-array u64 stdlib.io.ftoa-cap)]
    [la : i64 a.len]
    [lb : i64 b.len]
    [n : i64
      (if (> la lb)
        la
        lb)]
    [carry : u64 (cast 0 : u64)]
    [i : i64 0]
    (begin
      (while (< i n)
        (let
          [av : u64
            (if (< i la)
              (array-ref a.limbs i)
              (cast 0 : u64))]
          [bv : u64
            (if (< i lb)
              (array-ref b.limbs i)
              (cast 0 : u64))]
          [s : u64 (+ (+ av bv) carry)]
          (begin
            (set! (array-ref r i) (bit-and s stdlib.io.ftoa-mask32))
            (set! carry (shr s 32))
            (set! i (+ i 1)))))
      (when
        (> carry (cast 0 : u64))
        (begin
          (set! (array-ref r i) carry)
          (set! n (+ n 1))))
      (let
        [normalized-len : i64 (bn-norm-len r n)]
        (BigNum r normalized-len)))))

;: Product of BigNum a and a value m that fits in 32 bits.
(define (bn-mul-u32 [a : (& a BigNum)] [m : u64]) : BigNum
  (let
    [r : (__tl_dyn-array u64) (__tl_make-array u64 stdlib.io.ftoa-cap)]
    [la : i64 a.len]
    [carry : u64 (cast 0 : u64)]
    [i : i64 0]
    (begin
      (while (< i la)
        (let
          [p : u64 (+ (* (array-ref a.limbs i) m) carry)]
          (begin
            (set! (array-ref r i) (bit-and p stdlib.io.ftoa-mask32))
            (set! carry (shr p 32))
            (set! i (+ i 1)))))
      (while (> carry (cast 0 : u64))
        (begin
          (set! (array-ref r i) (bit-and carry stdlib.io.ftoa-mask32))
          (set! carry (shr carry 32))
          (set! i (+ i 1))))
      (let
        [normalized-len : i64 (bn-norm-len r i)]
        (BigNum r normalized-len)))))

;: BigNum a shifted left by n bits.
(define (bn-shl-bits [a : (& a BigNum)] [n : i64]) : BigNum
  (if (= a.len 0)
    (bn-zero)
    (let
      [limb-shift : i64 (/ n 32)]
      [bit-shift : i64 (% n 32)]
      [r : (__tl_dyn-array u64) (__tl_make-array u64 stdlib.io.ftoa-cap)]
      [la : i64 a.len]
      [carry : u64 (cast 0 : u64)]
      [i : i64 0]
      (begin
        (if (= bit-shift 0)
          (while (< i la)
            (begin
              (set! (array-ref r (+ i limb-shift)) (array-ref a.limbs i))
              (set! i (+ i 1))))
          (while (< i la)
            (let
              [v : u64 (array-ref a.limbs i)]
              [shifted : u64
                (bit-or (bit-and (shl v bit-shift) stdlib.io.ftoa-mask32) carry)]
              (begin
                (set! (array-ref r (+ i limb-shift)) shifted)
                (set! carry (shr v (- 32 bit-shift)))
                (set! i (+ i 1))))))
        (when
          (and (not (= bit-shift 0)) (> carry (cast 0 : u64)))
          (set! (array-ref r (+ la limb-shift)) carry))
        (let
          [normalized-len : i64 (bn-norm-len r (+ la (+ limb-shift 1)))]
          (BigNum r normalized-len))))))

;: BigNum a multiplied by ten raised to p, nine decimal digits (one 32-bit
;: multiplier) per pass.
(define (bn-mul-pow10 [a : BigNum] [p : i64]) : BigNum
  (let
    [r : BigNum a]
    [left : i64 p]
    [m : u64 (cast 1 : u64)]
    (begin
      (while (>= left 9)
        (begin
          (set! r (bn-mul-u32 r (cast 1000000000 : u64)))
          (set! left (- left 9))))
      (while (> left 0)
        (begin
          (set! m (* m (cast 10 : u64)))
          (set! left (- left 1))))
      (if (> m (cast 1 : u64))
        (bn-mul-u32 r m)
        r))))

;: Optional f64 result for deterministic decimal parsing.
(defenum IoFloatMaybeF64
  (IoFloatNoF64)
  (IoFloatSomeF64 f64))

;: Internal exact decimal components used by the f64 parser.
(defenum IoFloatMaybeDecimal
  (IoFloatNoDecimal)
  (IoFloatSomeDecimal bool BigNum i64))

;: True when c is an ASCII decimal digit.
(define (float-decimal-digit? [c : char]) : bool
  (and (>= c '0') (<= c '9')))

;: Numeric value of an ASCII decimal digit.
(define (float-decimal-digit-value [c : char]) : i64
  (- (cast c : i64) (cast '0' : i64)))

;: True when c is an exponent marker accepted by the float parser.
(define (float-exponent-char? [c : char]) : bool
  (or (= c 'e') (= c 'E')))

;: Append one decimal digit to an exact bignum significand, in place.
(define (float-bn-append-digit [value : BigNum] [digit : i64]) : BigNum
  (let
    [r : BigNum value]
    [len : i64 r.len]
    [carry : u64 (cast digit : u64)]
    [i : i64 0]
    (begin
      (while (< i len)
        (let
          [p : u64 (+ (* (array-ref r.limbs i) (cast 10 : u64)) carry)]
          (begin
            (set! (array-ref r.limbs i) (bit-and p stdlib.io.ftoa-mask32))
            (set! carry (shr p 32))
            (set! i (+ i 1)))))
      (if (> carry (cast 0 : u64))
        (begin
          (set! (array-ref r.limbs len) carry)
          (BigNum r.limbs (+ len 1)))
        r))))

;: Parse decimal text into exact sign, significand, and decimal exponent.
(define (float-parse-decimal [text : String]) : IoFloatMaybeDecimal
  (let
    [n : i64 (string-length text)]
    [index : i64 0]
    [negative : bool false]
    [significand : BigNum (stdlib.io.bn-zero)]
    [int-digits : i64 0]
    [frac-digits : i64 0]
    [exp-negative : bool false]
    [exp-value : i64 0]
    [exp-digits : i64 0]
    (if (= n 0)
      (IoFloatNoDecimal)
      (begin
        (if (= (string-ref text 0) '-')
          (begin
            (set! negative true)
            (set! index 1))
          unit)
        (while (if (< index n)
          (stdlib.io.float-decimal-digit? (string-ref text index))
          false)
          (let
            [digit : i64
              (stdlib.io.float-decimal-digit-value (string-ref text index))]
            (begin
              (set!
                significand
                (stdlib.io.float-bn-append-digit significand digit))
              (set! int-digits (+ int-digits 1))
              (set! index (+ index 1)))))
        (cond
          [(= (+ int-digits frac-digits) 0) (IoFloatNoDecimal)]
          [(= index n) (IoFloatSomeDecimal negative significand 0)]
          [(= (string-ref text index) '.')
            (begin
              (set! index (+ index 1))
              (while (if (< index n)
                (stdlib.io.float-decimal-digit? (string-ref text index))
                false)
                (let
                  [digit : i64
                    (stdlib.io.float-decimal-digit-value
                      (string-ref text index))]
                  (begin
                    (set!
                      significand
                      (stdlib.io.float-bn-append-digit significand digit))
                    (set! frac-digits (+ frac-digits 1))
                    (set! index (+ index 1)))))
              (if (= frac-digits 0)
                (IoFloatNoDecimal)
                (begin
                  (if (if (< index n)
                    (stdlib.io.float-exponent-char? (string-ref text index))
                    false)
                    (begin
                      (set! index (+ index 1))
                      (if (if (< index n)
                        (= (string-ref text index) '-')
                        false)
                        (begin
                          (set! exp-negative true)
                          (set! index (+ index 1)))
                        (if (if (< index n)
                          (= (string-ref text index) '+')
                          false)
                          (set! index (+ index 1))
                          unit))
                      (while (if (< index n)
                        (stdlib.io.float-decimal-digit? (string-ref text index))
                        false)
                        (let
                          [digit : i64
                            (stdlib.io.float-decimal-digit-value
                              (string-ref text index))]
                          (begin
                            (if (< exp-value 4000)
                              (set! exp-value (+ (* exp-value 10) digit))
                              unit)
                            (set! exp-digits (+ exp-digits 1))
                            (set! index (+ index 1)))))
                      (if (= exp-digits 0)
                        (set! index (+ n 1))
                        unit))
                    unit)
                  (if (!= index n)
                    (IoFloatNoDecimal)
                    (IoFloatSomeDecimal
                      negative
                      significand
                      (-
                        (if exp-negative
                          (- 0 exp-value)
                          exp-value)
                        frac-digits))))))]
          [(stdlib.io.float-exponent-char? (string-ref text index))
            (begin
              (set! index (+ index 1))
              (if (if (< index n)
                (= (string-ref text index) '-')
                false)
                (begin
                  (set! exp-negative true)
                  (set! index (+ index 1)))
                (if (if (< index n)
                  (= (string-ref text index) '+')
                  false)
                  (set! index (+ index 1))
                  unit))
              (while (if (< index n)
                (stdlib.io.float-decimal-digit? (string-ref text index))
                false)
                (let
                  [digit : i64
                    (stdlib.io.float-decimal-digit-value
                      (string-ref text index))]
                  (begin
                    (if (< exp-value 4000)
                      (set! exp-value (+ (* exp-value 10) digit))
                      unit)
                    (set! exp-digits (+ exp-digits 1))
                    (set! index (+ index 1)))))
              (if (if (= exp-digits 0)
                true
                (!= index n))
                (IoFloatNoDecimal)
                (IoFloatSomeDecimal
                  negative
                  significand
                  (if exp-negative
                    (- 0 exp-value)
                    exp-value))))]
          [else (IoFloatNoDecimal)])))))

;: Index of the highest set bit of m.
(define (ftoa-msb-index [m : u64]) : i64
  (let
    [i : i64 0]
    [v : u64 m]
    (begin
      (while (> v (cast 1 : u64))
        (begin
          (set! v (shr v 1))
          (set! i (+ i 1))))
      i)))

;: Bit length of a non-negative BigNum.
(define (float-bn-bit-length [value : (& value BigNum)]) : i64
  (let
    [len : i64 value.len]
    (if (= len 0)
      0
      (+
        (* (- len 1) 32)
        (+ (stdlib.io.ftoa-msb-index (array-ref value.limbs (- len 1))) 1)))))

;: Floor log2 of the positive rational `num / den`.
(define (float-ratio-floor-log2 [num : (& num BigNum)] [den : (& den BigNum)]) : i64
  (let
    [estimate : i64
      (-
        (stdlib.io.float-bn-bit-length num)
        (stdlib.io.float-bn-bit-length den))]
    (if (>= estimate 0)
      (let
        [shifted-den : BigNum (bn-shl-bits den estimate)]
        (if (>= (bn-cmp num shifted-den) 0)
          estimate
          (- estimate 1)))
      (let
        [shifted-num : BigNum (bn-shl-bits num (- 0 estimate))]
        (if (>= (bn-cmp shifted-num den) 0)
          estimate
          (- estimate 1))))))

;: Rounded quotient of `num / den`, ties to even, for a quotient below 2^64.
;: Knuth's algorithm D on the base-2^32 limbs: with both operands shifted so
;: the divisor's top limb has its high bit set, each quotient limb is
;: estimated from the top two remainder limbs, corrected against the next
;: divisor limb (after which it is at most one too large), multiplied out and
;: subtracted in place, and added back once if that subtraction borrows. The
;: remainder left behind (scaled by the same shift) then rounds the quotient
;: against half the divisor.
(define (float-round-div-u64 [num : (& num BigNum)] [den : (& den BigNum)]) : u64
  (let
    [n : i64 den.len]
    [m : i64 num.len]
    [ul : i64
      (+
        (if (> m n)
          m
          n)
        1)]
    [s : i64 (- 31 (stdlib.io.ftoa-msb-index (array-ref den.limbs (- n 1))))]
    [b : u64 (shl (cast 1 : u64) 32)]
    [mask : u64 stdlib.io.ftoa-mask32]
    [vn : (__tl_dyn-array u64) (__tl_make-array u64 n)]
    [un : (__tl_dyn-array u64) (__tl_make-array u64 ul)]
    [vtop : u64 (cast 0 : u64)]
    [q : u64 (cast 0 : u64)]
    [cmp : i64 0]
    [i : i64 0]
    [j : i64 (- m n)]
    (begin
      (while (< i n)
        (begin
          (set!
            (array-ref vn i)
            (bit-or
              (bit-and (shl (array-ref den.limbs i) s) mask)
              (if (> i 0)
                (shr (array-ref den.limbs (- i 1)) (- 32 s))
                (cast 0 : u64))))
          (set! i (+ i 1))))
      (set! i 0)
      (while (< i ul)
        (begin
          (set!
            (array-ref un i)
            (bit-or
              (if (< i m)
                (bit-and (shl (array-ref num.limbs i) s) mask)
                (cast 0 : u64))
              (if (and (> i 0) (<= i m))
                (shr (array-ref num.limbs (- i 1)) (- 32 s))
                (cast 0 : u64))))
          (set! i (+ i 1))))
      (set! vtop (array-ref vn (- n 1)))
      (while (>= j 0)
        (let
          [top : u64
            (bit-or
              (shl (array-ref un (+ j n)) 32)
              (array-ref un (+ j (- n 1))))]
          [qhat : u64 (/ top vtop)]
          [rhat : u64 (- top (* qhat vtop))]
          [carry : u64 (cast 0 : u64)]
          [borrow : u64 (cast 0 : u64)]
          [k : i64 0]
          (begin
            (while (if (< rhat b)
              (if (>= qhat b)
                true
                (if (> n 1)
                  (>
                    (* qhat (array-ref vn (- n 2)))
                    (bit-or (shl rhat 32) (array-ref un (+ j (- n 2)))))
                  false))
              false)
              (begin
                (set! qhat (- qhat (cast 1 : u64)))
                (set! rhat (+ rhat vtop))))
            (while (< k n)
              (let
                [p : u64 (+ (* qhat (array-ref vn k)) carry)]
                [sub : u64 (+ (bit-and p mask) borrow)]
                [cur : u64 (array-ref un (+ j k))]
                (begin
                  (set! carry (shr p 32))
                  (if (>= cur sub)
                    (begin
                      (set! (array-ref un (+ j k)) (- cur sub))
                      (set! borrow (cast 0 : u64)))
                    (begin
                      (set! (array-ref un (+ j k)) (- (+ cur b) sub))
                      (set! borrow (cast 1 : u64))))
                  (set! k (+ k 1)))))
            (let
              [sub : u64 (+ carry borrow)]
              [cur : u64 (array-ref un (+ j n))]
              (if (>= cur sub)
                (set! (array-ref un (+ j n)) (- cur sub))
                (begin
                  (set! (array-ref un (+ j n)) (bit-and (- (+ cur b) sub) mask))
                  (set! qhat (- qhat (cast 1 : u64)))
                  (set! carry (cast 0 : u64))
                  (set! k 0)
                  (while (< k n)
                    (let
                      [t : u64
                        (+ (+ (array-ref un (+ j k)) (array-ref vn k)) carry)]
                      (begin
                        (set! (array-ref un (+ j k)) (bit-and t mask))
                        (set! carry (shr t 32))
                        (set! k (+ k 1)))))
                  (set!
                    (array-ref un (+ j n))
                    (bit-and (+ (array-ref un (+ j n)) carry) mask)))))
            (set! q (bit-or (shl q 32) qhat))
            (set! j (- j 1)))))
      (if (> (shr (array-ref un (- n 1)) 31) (cast 0 : u64))
        (set! cmp 1)
        unit)
      (set! i (- n 1))
      (while (and (= cmp 0) (>= i 0))
        (let
          [twice : u64
            (bit-or
              (bit-and (shl (array-ref un i) 1) mask)
              (if (> i 0)
                (shr (array-ref un (- i 1)) 31)
                (cast 0 : u64)))]
          [v : u64 (array-ref vn i)]
          (begin
            (if (> twice v)
              (set! cmp 1)
              (if (< twice v)
                (set! cmp -1)
                unit))
            (set! i (- i 1)))))
      (if (or
        (> cmp 0)
        (and (= cmp 0) (= (bit-and q (cast 1 : u64)) (cast 1 : u64))))
        (+ q (cast 1 : u64))
        q))))

;: Rounded quotient of `num * 2^shift / den`, ties to even.
(define (float-round-scaled-u64 [num : BigNum] [den : BigNum] [shift : i64]) : u64
  (if (>= shift 0)
    (let
      [scaled-num : BigNum (stdlib.io.bn-shl-bits num shift)]
      (stdlib.io.float-round-div-u64 scaled-num den))
    (let
      [scaled-den : BigNum (stdlib.io.bn-shl-bits den (- 0 shift))]
      (stdlib.io.float-round-div-u64 num scaled-den))))

;: Reinterpret IEEE-754 binary64 bits as f64.
(define (float-f64-from-bits [bits : u64]) : f64
  (math.f64-from-bits bits))

;: Reinterpret an f64 as IEEE-754 binary64 bits.
(define (float-f64-bits [value : f64]) : u64
  (math.f64-to-bits value))

;: Reinterpret IEEE-754 binary32 bits as f32.
(define (float-f32-from-bits [bits : u32]) : f32
  (math.f32-from-bits bits))

;: Reinterpret an f32 as IEEE-754 binary32 bits.
(define (float-f32-bits [value : f32]) : u32
  (math.f32-to-bits value))

;: Return true when an f64 is neither NaN nor infinity.
(define (float-f64-finite? [value : f64]) : bool
  (math.f64-finite? value))

;: Return true when an f32 is neither NaN nor infinity.
(define (float-f32-finite? [value : f32]) : bool
  (math.f32-finite? value))

;: Return true when the f64 magnitude bits are zero.
(define (float-f64-zero-magnitude? [value : f64]) : bool
  (math.f64-signed-zero? value))

;: Return true when the f32 magnitude bits are zero.
(define (float-f32-zero-magnitude? [value : f32]) : bool
  (math.f32-signed-zero? value))

;: 10^k for 0 <= k <= 22: every such power is an exact binary64 value, and
;: so is each partial product on the way to it.
(define (float-exact-pow10 [k : i64]) : f64
  (let
    [result : f64 1.0]
    [i : i64 0]
    (begin
      (while (< i k)
        (begin
          (set! result (* result 10.0))
          (set! i (+ i 1))))
      result)))

;: Convert exact decimal components to an IEEE-754 binary64 value with exact
;: bignum arithmetic, rounding the ratio num/den once.
(define (float-decimal-to-f64-exact
  [negative : bool]
  [significand : BigNum]
  [decimal-exp : i64]) : IoFloatMaybeF64
  (let
    [sign-bit : u64
      (if negative
        (shl (cast 1 : u64) 63)
        (cast 0 : u64))]
    [num : BigNum significand]
    [den : BigNum (stdlib.io.bn-from-u64 (cast 1 : u64))]
    (if (= num.len 0)
      (IoFloatSomeF64 (stdlib.io.float-f64-from-bits sign-bit))
      (begin
        (if (>= decimal-exp 0)
          (set! num (stdlib.io.bn-mul-pow10 num decimal-exp))
          (set! den (stdlib.io.bn-mul-pow10 den (- 0 decimal-exp))))
        (let
          [e : i64 (stdlib.io.float-ratio-floor-log2 num den)]
          [two52 : u64 0x10000000000000]
          [two53 : u64 0x20000000000000]
          (if (> e 1023)
            (IoFloatNoF64)
            (if (>= e -1022)
              (let
                [m0 : u64 (stdlib.io.float-round-scaled-u64 num den (- 52 e))]
                [m : u64 m0]
                [exp : i64 e]
                (begin
                  (if (= m two53)
                    (begin
                      (set! m two52)
                      (set! exp (+ exp 1)))
                    unit)
                  (if (> exp 1023)
                    (IoFloatNoF64)
                    (IoFloatSomeF64
                      (stdlib.io.float-f64-from-bits
                        (bit-or
                          sign-bit
                          (bit-or
                            (shl (cast (+ exp 1023) : u64) 52)
                            (- m two52))))))))
              (let
                [m : u64 (stdlib.io.float-round-scaled-u64 num den 1074)]
                (if (= m (cast 0 : u64))
                  (IoFloatSomeF64 (stdlib.io.float-f64-from-bits sign-bit))
                  (if (>= m two52)
                    (IoFloatSomeF64
                      (stdlib.io.float-f64-from-bits
                        (bit-or sign-bit (shl (cast 1 : u64) 52))))
                    (IoFloatSomeF64
                      (stdlib.io.float-f64-from-bits (bit-or sign-bit m)))))))))))))

;: Convert exact decimal components to an IEEE-754 binary64 value.
;: Clinger's fast path first: a significand below 2^53 and 10^|e| for
;: |e| <= 22 are both exact binary64 values, so one IEEE multiply or divide
;: rounds their exact product or quotient correctly -- the value the exact
;: bignum ratio produces, at a fraction of its cost.
(define (float-decimal-to-f64
  [negative : bool]
  [significand : BigNum]
  [decimal-exp : i64]) : IoFloatMaybeF64
  (let
    [two53 : u64 0x20000000000000]
    [value : u64
      (cond
        [(= significand.len 0) (cast 0 : u64)]
        [(= significand.len 1) (array-ref significand.limbs 0)]
        [(= significand.len 2)
          (bit-or
            (array-ref significand.limbs 0)
            (shl (array-ref significand.limbs 1) 32))]
        [else two53])]
    (if (and (< value two53) (<= decimal-exp 22) (>= decimal-exp -22))
      (IoFloatSomeF64
        (stdlib.io.float-f64-from-bits
          (bit-or
            (if negative
              (shl (cast 1 : u64) 63)
              (cast 0 : u64))
            (stdlib.io.float-f64-bits
              (if (>= decimal-exp 0)
                (* (cast value : f64) (stdlib.io.float-exact-pow10 decimal-exp))
                (/
                  (cast value : f64)
                  (stdlib.io.float-exact-pow10 (- 0 decimal-exp))))))))
      (stdlib.io.float-decimal-to-f64-exact negative significand decimal-exp))))

;: Parse finite decimal text into an IEEE-754 binary64 value.
(define (float-parse-f64 [text : String]) : IoFloatMaybeF64
  (match (stdlib.io.float-parse-decimal text)
    [(IoFloatSomeDecimal negative significand decimal-exp)
      (stdlib.io.float-decimal-to-f64 negative significand decimal-exp)]
    [(IoFloatNoDecimal) (IoFloatNoF64)]))

;: Return `value` rounded to f32 precision and widened back to f64.
(define (float-round-f32-as-f64 [value : f64]) : f64
  (cast (cast value : f32) : f64))

;: Write a string to stderr without adding a newline.
(define (print-error [text : (& text str)]) : unit
  (let
    [status : i64
      (unsafe
        (write-string-fd-status 2 text))]
    (if (= status 0)
      unit
      (platform-exit 134))))

;: Abort the process after writing `message` to stderr.
(define (panic [message : (& message str)]) : never
  (begin
    (print-error message)
    (platform-exit 134)))

;: Alias for `panic`.
(define (error [message : (& message str)]) : never
  (panic message))

;: Return the number of process argv entries.
(define (arg-count) : i64
  (program-argc))

;: Return argv entry `index`, aborting on out-of-range indices.
(define (arg [index : i64]) : String
  (if (< index 0)
    (panic "tl: argv index out of bounds\n")
    (if (>= index (arg-count))
      (panic "tl: argv index out of bounds\n")
      (let
        [argv : (Ptr (Ptr u8))
          (unsafe
            (program-argv))]
        [raw : (Ptr u8)
          (unsafe
            (ptr-read (ptr-offset argv index)))]
        (unsafe
          (copy-c-string raw))))))

;: Read the entire seekable descriptor `fd` into an active-arena byte buffer.
(unsafe
  (define (try-read-fd-to-byte-buf [fd : i64] [path : (& str)]) : ResultIoBytes
    (let
      [end : i64
        (unsafe
          (stdlib.io.platform-lseek fd 0 2))]
      (when
        (< end 0)
        (return (ErrIoBytes (error-from-status path (last-error-code)))))
      (when
        (<
          (unsafe
            (stdlib.io.platform-lseek fd 0 0))
          0)
        (return (ErrIoBytes (error-from-status path (last-error-code)))))
      ;; A directory's end offset can be a filesystem cursor. Read before
      ;; allocating from that offset, and keep the first byte on success.
      (let
        [first : (__tl_dyn-array u8) (__tl_make-array u8 1)]
        [offset : i64
          (unsafe
            (platform-read fd (array-ptr first) 1))]
        (when
          (< offset 0)
          (return (ErrIoBytes (error-from-status path (last-error-code)))))
        (when
          (= offset 0)
          (return (OkIoBytes (byte_buf.from-array-prefix first 0))))
        (when
          (<= end offset)
          (return (OkIoBytes (byte_buf.from-array-prefix first end))))
        (let
          [buf : (__tl_dyn-array u8) (__tl_make-array u8 end)]
          (set! (array-ref buf 0) (array-ref first 0))
          (while (< offset end)
            (let
              [count : i64
                (unsafe
                  (stdlib.io.platform-read
                    fd
                    (ptr-offset (array-ptr buf) offset)
                    (- end offset)))]
              (when
                (< count 0)
                (return (ErrIoBytes (error-from-status path (last-error-code)))))
              (when (= count 0) (break))
              (+= offset count)))
          (OkIoBytes (byte_buf.from-array-prefix buf offset)))))))

;: Read a seekable descriptor, leaving it open and aborting on I/O failure.
(unsafe
  (define (read-fd-to-byte-buf [fd : i64]) : byte_buf.ByteBuf
    (match (unsafe
      (try-read-fd-to-byte-buf fd ""))
      [(OkIoBytes contents) contents]
      [(ErrIoBytes _) (panic "tl: read-file failed\n")])))

;: Return the host status code for reading `path`.
(define (read-file-status [path : (& path str)]) : i64
  (let
    [path-bytes : (__tl_dyn-array u8) (stdlib.io.c-string path)]
    [fd : i64
      (unsafe
        (stdlib.io.platform-open
          (stdlib.io.array-const-ptr path-bytes)
          (stdlib.io.open-read-flags)
          0))]
    (if (< fd 0)
      (stdlib.io.last-error-code)
      (let
        [probe : (__tl_dyn-array u8) (__tl_make-array u8 1)]
        [read-count : i64
          (unsafe
            (stdlib.io.platform-read fd (stdlib.io.array-ptr probe) 1))]
        [status : i64
          (if (< read-count 0)
            (stdlib.io.last-error-code)
            0)]
        (begin
          (unsafe
            (stdlib.io.platform-close fd))
          status)))))

;: Read a whole file into an active-arena byte buffer, aborting on host failure.
(define (read-file [path : String]) : byte_buf.ByteBuf
  (match (try-read-file (& path))
    [(OkIoBytes contents) contents]
    [(ErrIoBytes _) (panic "tl: read-file failed\n")]))

;: Write borrowed bytes to `path` using `flags`, returning a host status code.
(define (write-path-status
  [path : (& path str)]
  [contents : (& contents bytes)]
  [flags : i64]) : i64
  (let
    [path-bytes : (__tl_dyn-array u8) (c-string path)]
    [fd : i64
      (unsafe
        (platform-open (array-const-ptr path-bytes) flags (open-mode)))]
    (if (< fd 0)
      (last-error-code)
      (let
        [status : i64
          (unsafe
            (write-bytes-fd-status fd contents))]
        [close-status : i64
          (unsafe
            (platform-close fd))]
        (if (= status 0)
          (if (< close-status 0)
            (last-error-code)
            0)
          status)))))

;: Return the host status code for writing borrowed bytes to `path`.
(define (write-file-status
  [path : (& path str)]
  [contents : (& contents bytes)]) : i64
  (stdlib.io.write-path-status
    path
    contents
    (stdlib.io.open-write-truncate-flags)))

;: Render the raw `write-file` panic payload with path and host status.
(define (write-file-failure-message [path : (& path str)] [status : i64]) : String
  (str_cat.str-cat
    "tl: write-file failed: "
    (stdlib.io.error-message (stdlib.io.error-from-status path status))
    "\n"))

;: Write borrowed bytes to a whole file, aborting on host write failure.
(define (write-file [path : (& path str)] [contents : (& contents bytes)]) : unit
  (let
    [status : i64 (stdlib.io.write-file-status path contents)]
    (if (= status 0)
      unit
      (begin
        (print-error (stdlib.io.write-file-failure-message path status))
        (platform-exit 134)))))

;: Return the host status code for appending borrowed bytes to `path`.
(define (append-file-status
  [path : (& path str)]
  [contents : (& contents bytes)]) : i64
  (stdlib.io.write-path-status
    path
    contents
    (stdlib.io.open-write-append-flags)))

;: Return the host status code for probing `path`.
(define (file-exists-status [path : String]) : i64
  (let
    [path-bytes : (__tl_dyn-array u8) (stdlib.io.c-string path)]
    [status : i64
      (unsafe
        (stdlib.io.platform-access (stdlib.io.array-const-ptr path-bytes) 0))]
    (if (= status 0)
      0
      (stdlib.io.last-error-code))))

;: Return true when `path` exists, aborting on hard host probe failure.
(define (file-exists? [path : String]) : bool
  (let
    [status : i64 (stdlib.io.file-exists-status path)]
    (if (= status 0)
      true
      (if (status-expected-absence? status)
        false
        (panic "tl: file-exists? failed\n")))))

;: Return a generation-checked stdlib file handle token or negative status for
;: opening `path`.
(unsafe
  (define (file-open-status [path : String] [mode : i64]) : i64
    (let
      [path-bytes : (__tl_dyn-array u8) (stdlib.io.c-string path)]
      [handle : i64
        (unsafe
          (io_core.io-file-alloc-handle!))]
      (when (< handle 0) (return (stdlib.io.neg-status 38)))
      (unsafe
        (let
          [fd : i64
            (stdlib.io.platform-open
              (stdlib.io.array-const-ptr path-bytes)
              (stdlib.io.open-flags-for-mode mode)
              (stdlib.io.open-mode))]
          (if (< fd 0)
            (let
              [status : i64 (stdlib.io.neg-status (stdlib.io.last-error-code))]
              (io_core.io-file-set-state! handle io_core.io-file-free)
              status)
            (begin
              (io_core.io-file-i64-set! (io_core.io-file-fds-ptr) handle fd)
              (io_core.io-file-i64-set! (io_core.io-file-modes-ptr) handle mode)
              (io_core.io-file-publish! handle))))))))

;: Return the host status code for closing the file a handle token names.
(unsafe
  (define (file-close-status [token : i64]) : i64
    (unsafe
      (if (io_core.io-file-acquire! token)
        (let
          [raw : i64 (io_core.io-file-token-slot token)]
          [fd : i64 (io_core.io-file-i64-ref (io_core.io-file-fds-ptr) raw)]
          [status : i64
            (if (< (stdlib.io.platform-close fd) 0)
              (stdlib.io.last-error-code)
              0)]
          (io_core.io-file-handle-clear! raw)
          (io_core.io-file-release! raw)
          status)
        38))))

;: The caller owns the busy slot through this read and its cache update.
(unsafe
  (define (file-read-chunk-locked-status [raw : i64] [count : i64]) : i64
    (unsafe
      (when
        (!= (io_core.io-file-i64-ref (io_core.io-file-modes-ptr) raw) 0)
        (return 38))
      (when (< count 0) (return 22))
      (let
        [bytes : byte_buf.ByteBuf
          (if (= count 0)
            (byte_buf.new)
            (let
              [buf : (__tl_dyn-array u8) (__tl_make-array u8 count)]
              [fd : i64 (io_core.io-file-i64-ref (io_core.io-file-fds-ptr) raw)]
              [read-count : i64 (platform-read fd (array-ptr buf) count)]
              (when (< read-count 0) (return (last-error-code)))
              (io_core.io-file-bool-set!
                (io_core.io-file-eofs-ptr)
                raw
                (= read-count 0))
              (byte_buf.from-array-prefix buf read-count)))]
        (io_core.io-file-byte-buf-set!
          (io_core.io-file-last-bytes-ptr)
          raw
          bytes)
        (io_core.io-file-bool-set! (io_core.io-file-last-ready-ptr) raw true)
        0))))

;: Report a host read status, leaving its snapshot available to raw callers.
(unsafe
  (define (file-read-chunk-status [token : i64] [count : i64]) : i64
    (unsafe
      (if (io_core.io-file-acquire! token)
        (let
          [raw : i64 (io_core.io-file-token-slot token)]
          [status : i64 (file-read-chunk-locked-status raw count)]
          (io_core.io-file-set-state! raw io_core.io-file-open)
          status)
        38))))

;: Write the entire view while this slot's descriptor is pinned.
(unsafe
  (define (file-write-status [token : i64] [contents : (& contents bytes)]) : i64
    (unsafe
      (when (not (io_core.io-file-acquire! token)) (return 38))
      (let
        [raw : i64 (io_core.io-file-token-slot token)]
        [status : i64
          (if (= (io_core.io-file-i64-ref (io_core.io-file-modes-ptr) raw) 0)
            38
            (write-bytes-fd-status
              (io_core.io-file-i64-ref (io_core.io-file-fds-ptr) raw)
              contents))]
        (io_core.io-file-set-state! raw io_core.io-file-open)
        status))))

;: Flush the pinned write-mode descriptor.
(unsafe
  (define (file-flush-status [token : i64]) : i64
    (unsafe
      (when (not (io_core.io-file-acquire! token)) (return 38))
      (let
        [raw : i64 (io_core.io-file-token-slot token)]
        [status : i64
          (cond
            [(= (io_core.io-file-i64-ref (io_core.io-file-modes-ptr) raw) 0) 38]
            [(<
                (platform-flush
                  (io_core.io-file-i64-ref (io_core.io-file-fds-ptr) raw))
                0)
              (last-error-code)]
            [else 0])]
        (io_core.io-file-set-state! raw io_core.io-file-open)
        status))))

;: Raw callers must keep the cached read's source arena live.
(unsafe
  (define (file-read-chunk-bytes [token : i64]) : byte_buf.ByteBuf
    (unsafe
      (when (not (io_core.io-file-acquire! token)) (return (byte_buf.new)))
      (let
        [raw : i64 (io_core.io-file-token-slot token)]
        [bytes : byte_buf.ByteBuf
          (if (io_core.io-file-bool-ref (io_core.io-file-last-ready-ptr) raw)
            (io_core.io-file-byte-buf-ref (io_core.io-file-last-bytes-ptr) raw)
            (byte_buf.new))]
        (io_core.io-file-set-state! raw io_core.io-file-open)
        bytes))))

;: Return the sticky EOF bit cached for a raw stdlib handle id.
(unsafe
  (define (file-read-chunk-eof? [token : i64]) : bool
    (unsafe
      (when (not (io_core.io-file-acquire! token)) (return true))
      (let
        [raw : i64 (io_core.io-file-token-slot token)]
        [eof : bool (io_core.io-file-bool-ref (io_core.io-file-eofs-ptr) raw)]
        (io_core.io-file-set-state! raw io_core.io-file-open)
        eof))))

;: Read up to `count` stdin bytes into an active-arena buffer.
(define (read-stdin-bytes [count : i64]) : byte_buf.ByteBuf
  (if (< count 0)
    (panic "tl: stdin failed\n")
    (if (= count 0)
      (byte_buf.new)
      (let
        [buf : (__tl_dyn-array u8) (__tl_make-array u8 count)]
        [offset : i64 0]
        [done : bool false]
        (begin
          (while (not done)
            (if (>= offset count)
              (begin
                (atomic.atomic-i64-store! (& io-stdin-eof-state) 0 0)
                (set! done true))
              (let
                [read-count : i64
                  (unsafe
                    (platform-read
                      0
                      (ptr-offset (array-ptr buf) offset)
                      (- count offset)))]
                (if (< read-count 0)
                  (panic "tl: stdin failed\n")
                  (if (= read-count 0)
                    (begin
                      (atomic.atomic-i64-store! (& io-stdin-eof-state) 0 1)
                      (set! done true))
                    (set! offset (+ offset read-count)))))))
          (byte_buf.from-array-prefix buf offset))))))

;: Read one stdin line as bytes without the trailing newline.
(define (read-stdin-line) : byte_buf.ByteBuf
  (let
    [out : byte_buf.ByteBuf (byte_buf.new)]
    [one : (__tl_dyn-array u8) (__tl_make-array u8 1)]
    [done : bool false]
    (begin
      (while (not done)
        (let
          [read-count : i64
            (unsafe
              (platform-read 0 (array-ptr one) 1))]
          (if (< read-count 0)
            (panic "tl: stdin failed\n")
            (if (= read-count 0)
              (begin
                (atomic.atomic-i64-store! (& io-stdin-eof-state) 0 1)
                (set! done true))
              (let
                [byte : u8 (array-ref one 0)]
                (if (= (cast byte : i64) 10)
                  (set! done true)
                  (begin
                    (set! out (byte_buf.push out byte))
                    (set! done false))))))))
      out)))

;: Return the sticky stdin EOF state.
(define (stdin-eof?) : bool
  (= (atomic.atomic-i64-load (& io-stdin-eof-state) 0) 1))

;: Flush stdout. The freestanding runtime writes stdout through direct,
;: unbuffered OS calls (the Linux `write` syscall, Windows `WriteFile`), so there
;: is no userspace buffer to flush — this is a genuine no-op. (Replaces the former
;: `fflush` libc shim, which was itself a no-op stub.)
(define (flush-stdout) : unit
  unit)

;: Structured file I/O failures.
;:
;: `IoSystemCode` stores a target-specific positive error code and path.
(defenum IoError
  (IoNotFound String)
  (IoPermissionDenied String)
  (IoInvalidPath String)
  (IoUnsupported String)
  (IoInterrupted String)
  (IoSystemCode i64 String)
  (IoUnknown String))

;: Result type for string-returning file I/O APIs.
(defenum ResultIoString
  (OkIoString String)
  (ErrIoString IoError))

;: Result type for active-arena byte-buffer file reads.
(defenum ResultIoBytes
  (OkIoBytes byte_buf.ByteBuf)
  (ErrIoBytes IoError))

;: Result type for unit-returning file I/O APIs.
(defenum ResultIoUnit
  (OkIoUnit)
  (ErrIoUnit IoError))

;: Result type for bool-returning file I/O APIs.
(defenum ResultIoBool
  (OkIoBool bool)
  (ErrIoBool IoError))

;: Return the host status code from a system-code error, or `fallback`.
(define (error-system-code-or [error : IoError] [fallback : i64]) : i64
  (match error
    [(IoSystemCode code _) code]
    [_ fallback]))

;: Return true when a unit result succeeded.
(define (result-unit-ok? [result : ResultIoUnit]) : bool
  (match result
    [(OkIoUnit) true]
    [(ErrIoUnit _) false]))

;: Return the unit-result error, or `fallback` when the result succeeded.
(define (result-unit-error-or [result : ResultIoUnit] [fallback : IoError]) : IoError
  (match result
    [(OkIoUnit) fallback]
    [(ErrIoUnit error) error]))

;: Return true when a string result succeeded.
(define (result-string-ok? [result : ResultIoString]) : bool
  (match result
    [(OkIoString _) true]
    [(ErrIoString _) false]))

;: Return the string-result value, or `fallback` when the result failed.
(define (result-string-value-or [result : ResultIoString] [fallback : String]) : String
  (match result
    [(OkIoString value) value]
    [(ErrIoString _) fallback]))

;: Return the string-result error, or `fallback` when the result succeeded.
(define (result-string-error-or [result : ResultIoString] [fallback : IoError]) : IoError
  (match result
    [(OkIoString _) fallback]
    [(ErrIoString error) error]))

;: Return true when a byte-buffer result succeeded.
(define (result-bytes-ok? [result : ResultIoBytes]) : bool
  (match result
    [(OkIoBytes _) true]
    [(ErrIoBytes _) false]))

;: Return the byte-buffer result value, or `fallback` when the read failed.
(define (result-bytes-value-or
  [result : ResultIoBytes]
  [fallback : byte_buf.ByteBuf]) : byte_buf.ByteBuf
  (match result
    [(OkIoBytes value) value]
    [(ErrIoBytes _) fallback]))

;: Return the byte-buffer result error, or `fallback` on success.
(define (result-bytes-error-or [result : ResultIoBytes] [fallback : IoError]) : IoError
  (match result
    [(OkIoBytes _) fallback]
    [(ErrIoBytes error) error]))

;: Return true when a bool result succeeded.
(define (result-bool-ok? [result : ResultIoBool]) : bool
  (match result
    [(OkIoBool _) true]
    [(ErrIoBool _) false]))

;: Return the bool-result value, or `fallback` when the result failed.
(define (result-bool-value-or [result : ResultIoBool] [fallback : bool]) : bool
  (match result
    [(OkIoBool value) value]
    [(ErrIoBool _) fallback]))

;: Return the bool-result error, or `fallback` when the result succeeded.
(define (result-bool-error-or [result : ResultIoBool] [fallback : IoError]) : IoError
  (match result
    [(OkIoBool _) fallback]
    [(ErrIoBool error) error]))

;: Lexical cleanup of a handle token: close the file only while the token
;: still names its slot's live generation. Explicit `file-close` poisons the
;: token first, so this is a no-op after it; close failures are reported only
;: by `file-close`.
(unsafe
  (define (file-handle-token-cleanup [token : i64]) : unit
    (if (> token 0)
      (let
        [_status : i64
          (unsafe
            (file-close-status token))]
        unit)
      unit)))

;: Cleanup-owning, move-only stdlib file handle.
;:
;: Its private token packs a file-table slot with the exact generation that
;: slot issued for this open. Outside `stdlib.io` no code, safe or unsafe, can
;: construct one or read, write or reflect its token, and copying is a move.
;: `file-close` consumes it and reports the host close result; otherwise the
;: owner's scope closes a still-open file once without reporting.
(defstruct FileHandle
  (:cleanup cleanup-file-handle)
  (token i64 (:opaque) (:cleanup file-handle-token-cleanup)))

;: Formatter writer key under which a borrowed handle's token is registered.
(define (file-handle-writer-key) : String
  (format_writer_core.format-writer-key FileHandle))

;: Register a borrowed handle with the Formatter writer registry for one
;: `format.write!` call. The returned registry token, not the handle token, is
;: the callback context. Each call adds a registry entry that only
;: `format_writer_core.format-writer-unregister` removes, so it is unsafe;
;: the macro unregisters the token before the call returns.
(unsafe
  ;; lint-allow: function-name-case -- exact nominal suffix is the writer key.
  (define (format-writer-register-FileHandle [handle : (& handle FileHandle)]) : i64
    (unsafe
      (format_writer_core.format-writer-register
        handle.token
        (file-handle-writer-key)))))

;: Bounded Formatter destination adapter. It leases the registered handle
;: token, which the file table validates again by generation before writing.
;; lint-allow: function-name-case -- exact nominal suffix is the writer key.
(define (format-write-raw-FileHandle [context : i64] [data : String]) : i64
  (let
    [key : String (file-handle-writer-key)]
    [token : i64
      (unsafe
        (format_writer_core.format-writer-acquire-address context (& key)))]
    (if (= token 0)
      format_writer_core.invalid-context-status
      (let
        [status : i64
          (unsafe
            (file-write-status token (byte_buf.str-as-bytes (& data))))]
        (unsafe
          (format_writer_core.format-writer-release context))
        status))))

;: File open mode for v1 streaming handles.
(defenum OpenMode
  (OpenRead)
  (OpenWriteTruncate)
  (OpenWriteAppend)
  (OpenWriteCreateNew))

;: Cleanup-owning result of file-handle opening. Dropping an unmatched
;: success closes its handle.
(defenum ResultIoFile
  (:cleanup cleanup-result-io-file)
  (OkIoFile FileHandle (:owned))
  (ErrIoFile IoError))

;: Return true when a file-open result succeeded.
(define (result-file-ok? [result : (& result ResultIoFile)]) : bool
  (match result
    [(OkIoFile _) true]
    [(ErrIoFile _) false]))

;: Streaming file read chunk backed by an active-arena owned byte buffer.
(defstruct FileRead
  (bytes byte_buf.ByteBuf)
  (eof bool))

;: Result type for streaming file reads.
(defenum ResultIoRead
  (OkIoRead FileRead)
  (ErrIoRead IoError))

;: Stdin read result containing owned bytes plus the post-read EOF flag.
(defstruct StdinRead
  (bytes byte_buf.ByteBuf)
  (eof bool))

;: Portable errno-style status code used by stdlib host helpers for success.
(define io-status-ok : i64
  0)

;: Common host status code for interrupted syscalls.
(define io-status-interrupted : i64
  4)

;: Common host status code for I/O errors such as short writes.
(define io-status-io-error : i64
  5)

;: Common host status code for paths that cannot be accessed due to permissions.
(define io-status-permission-denied : i64
  13)

;: Common host status code for a missing file or final path component.
(define io-status-not-found : i64
  2)

;: Common host status code for a missing path prefix component.
(define io-status-not-directory : i64
  20)

;: Common host status code for trying to read a directory as a file.
(define io-status-is-directory : i64
  21)

;: Common host status code for unsupported operations.
(define io-status-unsupported : i64
  38)

;: Common host status code for invalid arguments or path encodings.
(define io-status-invalid : i64
  22)

;: Common Linux host status code for an overlong path.
(define io-status-name-too-long : i64
  36)

;: Copy a borrowed path into an owned String for public diagnostics.
(define (copy-path [path : (& path str)]) : String
  (string.copy path))

;: Return true when `path` is syntactically empty.
(define (empty-path? [path : (& path str)]) : bool
  (= (string-length path) 0))

;: Render an I/O error into a human-readable diagnostic string.
(define (error-message [error : IoError]) : String
  (match error
    [(IoNotFound path) (str_cat.str-cat "io: not found: " path)]
    [(IoPermissionDenied path) (str_cat.str-cat "io: permission denied: " path)]
    [(IoInvalidPath path) (str_cat.str-cat "io: invalid path: " path)]
    [(IoUnsupported message) (str_cat.str-cat "io: unsupported: " message)]
    [(IoInterrupted path) (str_cat.str-cat "io: interrupted: " path)]
    [(IoSystemCode code path)
      (str_cat.str-cat "io: system error " (string.int->string code) ": " path)]
    [(IoUnknown path) (str_cat.str-cat "io: unknown failure: " path)]))

;: Return true when `error` is a not-found diagnostic.
(define (error-not-found? [error : IoError]) : bool
  (match error
    [(IoNotFound _) true]
    [_ false]))

;: Return true when `error` is an invalid-path diagnostic.
(define (error-invalid-path? [error : IoError]) : bool
  (match error
    [(IoInvalidPath _) true]
    [_ false]))

;: Return true when `error` is an unsupported-runtime diagnostic.
(define (error-unsupported? [error : IoError]) : bool
  (match error
    [(IoUnsupported _) true]
    [_ false]))

;: Return true when `code` means a path is absent rather than a hard probe error.
(define (status-expected-absence? [code : i64]) : bool
  (if (= code stdlib.io.io-status-not-found)
    true
    (cfg
      windows
      (if (= code 3)
        true
        (= code stdlib.io.io-status-not-directory))
      (= code stdlib.io.io-status-not-directory))))

;: Construct an invalid-path diagnostic from a borrowed path.
(define (invalid-path-error [path : (& path str)]) : IoError
  (IoInvalidPath (stdlib.io.copy-path path)))

;: Convert a runtime status code into the public structured error model.
(define (error-from-status [path : (& path str)] [code : i64]) : IoError
  (let
    [owned-path : String (stdlib.io.copy-path path)]
    (cond
      [(stdlib.io.status-expected-absence? code) (IoNotFound owned-path)]
      [(= code stdlib.io.io-status-permission-denied)
        (IoPermissionDenied owned-path)]
      [(= code stdlib.io.io-status-invalid) (IoInvalidPath owned-path)]
      [(= code stdlib.io.io-status-name-too-long) (IoInvalidPath owned-path)]
      [(= code stdlib.io.io-status-interrupted) (IoInterrupted owned-path)]
      [(= code stdlib.io.io-status-is-directory) (IoUnsupported owned-path)]
      [(= code stdlib.io.io-status-unsupported) (IoUnsupported owned-path)]
      [(= code stdlib.io.io-status-ok) (IoUnknown owned-path)]
      [else (IoSystemCode code owned-path)])))

;: Convert a runtime status code for an already-owned path.
(define (error-from-owned-status [path : String] [code : i64]) : IoError
  (cond
    [(stdlib.io.status-expected-absence? code) (IoNotFound path)]
    [(= code stdlib.io.io-status-permission-denied) (IoPermissionDenied path)]
    [(= code stdlib.io.io-status-invalid) (IoInvalidPath path)]
    [(= code stdlib.io.io-status-name-too-long) (IoInvalidPath path)]
    [(= code stdlib.io.io-status-interrupted) (IoInterrupted path)]
    [(= code stdlib.io.io-status-is-directory) (IoUnsupported path)]
    [(= code stdlib.io.io-status-unsupported) (IoUnsupported path)]
    [(= code stdlib.io.io-status-ok) (IoUnknown path)]
    [else (IoSystemCode code path)]))

;: Convert a status code for a fixed diagnostic label.
(define (error-from-label [label : String] [code : i64]) : IoError
  (let
    [path : String label]
    (error-from-status (& path) code)))

;: Convert an open mode into the stdlib helper's compact mode code.
(define (open-mode-code [mode : OpenMode]) : i64
  (match mode
    [(OpenRead) 0]
    [(OpenWriteTruncate) 1]
    [(OpenWriteAppend) 2]
    [(OpenWriteCreateNew) 3]))

;: Diagnostic payload for invalid or already-closed file handles.
(define (file-handle-invalid-message) : String
  "file handle is closed or invalid")

;: Diagnostic payload for invalid streaming reads.
(define (file-read-unsupported-message) : String
  "file handle is closed, invalid, or not open for reading")

;: Diagnostic payload for invalid streaming writes.
(define (file-write-unsupported-message) : String
  "file handle is closed, invalid, or not open for writing")

;: Diagnostic payload for invalid streaming flushes.
(define (file-flush-unsupported-message) : String
  "file handle is closed, invalid, or not open for writing")

;: Diagnostic payload for invalid streaming read counts.
(define (file-read-invalid-count-message) : String
  "file-read-chunk count must be non-negative")

;: Open `path` in `mode`, returning a stdlib-managed file handle.
;:
;: The returned handle must be passed to `file-close`. Empty paths return
;: `IoInvalidPath`; unsupported targets and mode/host failures are reported as
;: structured `IoError` values.
(define (file-open [path : (& path str)] [mode : OpenMode]) : ResultIoFile
  (let
    [path-text : String (string.copy path)]
    (if (empty-path? path)
      (ErrIoFile (invalid-path-error path))
      (let
        [raw : i64
          (unsafe
            (file-open-status path-text (open-mode-code mode)))]
        (if (< raw 0)
          (ErrIoFile (error-from-status path (- 0 raw)))
          (OkIoFile (FileHandle raw)))))))

;: Close a stdlib-managed file handle.
;:
;: Consumes the handle. Its token is poisoned before the one host close
;: attempt, so the handle's own cleanup does nothing afterwards; the slot is
;: released whatever the host reports, and returns `OkIoUnit` or the host
;: error. A handle whose file is no longer open returns
;: `ErrIoUnit (IoUnsupported ...)`.
(define (file-close [handle : FileHandle]) : ResultIoUnit
  (let
    [token : i64 handle.token]
    [_poisoned : unit (set! handle.token 0)]
    [_discharged : unit (cleanup-file-handle handle)]
    [status : i64
      (unsafe
        (file-close-status token))]
    (if (= status io-status-ok)
      OkIoUnit
      (if (= status io-status-unsupported)
        (ErrIoUnit (IoUnsupported (file-handle-invalid-message)))
        (ErrIoUnit (error-from-label "file-close" status))))))

;: Set an open file's position to an absolute byte offset.
;:
;: Seeking is not yet part of the safe surface.
(unsafe
  (define (file-seek [handle : (& handle FileHandle)] [offset : i64]) : ResultIoUnit
    (let
      [raw : i64 (io_core.io-file-token-slot handle.token)]
      (unsafe
        (when
          (not (io_core.io-file-acquire! handle.token))
          (return (ErrIoUnit (IoUnsupported (file-handle-invalid-message)))))
        (let
          [fd : i64 (io_core.io-file-i64-ref (io_core.io-file-fds-ptr) raw)]
          [position : i64 (platform-lseek fd offset 0)]
          [status : i64
            (if (< position 0)
              (last-error-code)
              0)]
          (when
            (>= position 0)
            (io_core.io-file-bool-set! (io_core.io-file-eofs-ptr) raw false)
            (io_core.io-file-bool-set!
              (io_core.io-file-last-ready-ptr)
              raw
              false))
          (io_core.io-file-set-state! raw io_core.io-file-open)
          (if (< position 0)
            (ErrIoUnit (error-from-label "file-seek" status))
            OkIoUnit))))))

;: Return the owned buffer captured by a streaming file read.
(define (file-read-bytes [read : FileRead]) : byte_buf.ByteBuf
  read.bytes)

;: Return true when a streaming file read observed EOF after the read.
(define (file-read-eof? [read : FileRead]) : bool
  read.eof)

;: Read up to `count` bytes from a stdlib-managed read-mode file handle.
;:
;: A short read does not imply EOF; EOF becomes true only after the stdlib
;: receives a zero-byte host read.
;:
;: For a valid read-mode handle and positive `count`, this allocates the full
;: `count` bytes in the active arena before host I/O. A short read exposes only
;: the returned prefix; it does not shrink the allocation. A host error also
;: leaves that allocation in the arena. Dropping or replacing the result does
;: not reclaim it; the owning arena must be rewound, reset, or destroyed.
;:
;: Do not repeatedly request the total remaining capacity in a long-lived
;: arena: many one-byte reads can retain nearly that whole capacity per read.
;: Instead, allocate a fixed-capacity output buffer outside the loop. In each
;: iteration, use `(with-arena scratch ...)` for a read capped independently of
;: the total input size, for example `min(8192, remaining)`. Copy only the live
;: bytes into the preallocated outer slots, then update the outer live length.
;: Do not grow the outer buffer inside scratch: growth allocates there. Let
;: only scalar progress, EOF, and error facts leave scratch, so every temporary
;: read allocation is reclaimed before the next iteration.
;:
;: Enforce the total input limit separately, stop on errors or EOF, reject a
;: zero-byte non-EOF read rather than spinning, and close the handle on every
;: exit path. A zero-count request preserves EOF and cannot make progress.
(define (file-read-chunk [handle : (& handle FileHandle)] [count : i64]) : ResultIoRead
  (if (< count 0)
    (ErrIoRead (IoInvalidPath (file-read-invalid-count-message)))
    (let
      [raw : i64 (io_core.io-file-token-slot handle.token)]
      (unsafe
        (when
          (not (io_core.io-file-acquire! handle.token))
          (return (ErrIoRead (IoUnsupported (file-read-unsupported-message)))))
        (let
          [status : i64 (file-read-chunk-locked-status raw count)]
          [result : ResultIoRead
            (cond
              [(= status io-status-ok)
                (OkIoRead
                  (FileRead
                    (io_core.io-file-byte-buf-ref
                      (io_core.io-file-last-bytes-ptr)
                      raw)
                    (io_core.io-file-bool-ref (io_core.io-file-eofs-ptr) raw)))]
              [(= status io-status-unsupported)
                (ErrIoRead (IoUnsupported (file-read-unsupported-message)))]
              [else (ErrIoRead (error-from-label "file-read-chunk" status))])]
          (io_core.io-file-set-state! raw io_core.io-file-open)
          result)))))

;: Write all of `contents` through a live handle and return the host status:
;: 0, the unsupported status 38 for a closed or read-mode handle, or a host
;: error code. `file-write` maps the same status to `ResultIoUnit`.
(define (file-write-handle-status
  [handle : (& handle FileHandle)]
  [contents : (& contents bytes)]) : i64
  (unsafe
    (file-write-status handle.token contents)))

;: Write `contents` to a stdlib-managed write-mode file handle.
;:
;: The stdlib retries short host writes until all bytes are accepted or a
;: host error is returned. Closed, invalid, read-only, and unsupported handles
;: return `IoUnsupported`.
(define (file-write
  [handle : (& handle FileHandle)]
  [contents : (& contents bytes)]) : ResultIoUnit
  (let
    [status : i64 (file-write-handle-status handle contents)]
    (if (= status io-status-ok)
      OkIoUnit
      (if (= status io-status-unsupported)
        (ErrIoUnit (IoUnsupported (file-write-unsupported-message)))
        (ErrIoUnit (error-from-label "file-write" status))))))

;: Flush a stdlib-managed write-mode file handle.
;:
;: Closed, invalid, read-only, and unsupported handles return
;: `IoUnsupported`; host flush failures are mapped through `error-from-status`.
(define (file-flush [handle : (& handle FileHandle)]) : ResultIoUnit
  (let
    [status : i64
      (unsafe
        (file-flush-status handle.token))]
    (if (= status io-status-ok)
      OkIoUnit
      (if (= status io-status-unsupported)
        (ErrIoUnit (IoUnsupported (file-flush-unsupported-message)))
        (ErrIoUnit (error-from-label "file-flush" status))))))

;: Read `path` and return either its contents or a structured I/O error.
;:
;: Missing paths return `IoNotFound`. Empty paths return `IoInvalidPath`.
(define (try-read-file [path : (& path str)]) : ResultIoBytes
  (if (empty-path? path)
    (ErrIoBytes (invalid-path-error path))
    (let
      [path-bytes : (__tl_dyn-array u8) (c-string path)]
      [fd : i64
        (unsafe
          (platform-open (array-const-ptr path-bytes) (open-read-flags) 0))]
      (if (< fd 0)
        (ErrIoBytes (error-from-status path (last-error-code)))
        (let
          [result : ResultIoBytes
            (unsafe
              (try-read-fd-to-byte-buf fd path))]
          (unsafe
            (platform-close fd))
          result)))))

;: Write `contents` to `path`, returning a structured result.
;:
;: Empty paths return `IoInvalidPath`.
(define (try-write-file [path : (& path str)] [contents : (& contents bytes)]) : ResultIoUnit
  (let
    [path-text : String (string.copy path)]
    (if (empty-path? path)
      (ErrIoUnit (invalid-path-error path))
      (let
        [status : i64 (write-file-status path-text contents)]
        (if (= status io-status-ok)
          OkIoUnit
          (ErrIoUnit (error-from-status path status)))))))

;: Probe whether `path` exists, returning a structured result.
;:
;: Missing paths are represented as `OkIoBool false`, because absence is an
;: expected result of an existence probe. Empty paths return `IoInvalidPath`.
(define (try-file-exists? [path : (& path str)]) : ResultIoBool
  (let
    [path-text : String (string.copy path)]
    (if (empty-path? path)
      (ErrIoBool (invalid-path-error path))
      (let
        [status : i64 (file-exists-status path-text)]
        (if (= status io-status-ok)
          (OkIoBool true)
          (if (status-expected-absence? status)
            (OkIoBool false)
            (ErrIoBool (error-from-status path status))))))))

;: Append `contents` to `path`, returning a structured result.
;:
;: The runtime opens the path in host append mode where available, preserving
;: existing contents and creating the file when missing. Empty paths return
;: `IoInvalidPath`.
(define (try-append-file [path : (& path str)] [contents : (& contents bytes)]) : ResultIoUnit
  (let
    [path-text : String (string.copy path)]
    (if (empty-path? path)
      (ErrIoUnit (invalid-path-error path))
      (let
        [status : i64 (append-file-status path-text contents)]
        (if (= status io-status-ok)
          OkIoUnit
          (ErrIoUnit (error-from-status path status)))))))

;: Read `path` if it exists, otherwise return the caller-provided buffer.
(define (read-file-or [path : (& path str)] [fallback : byte_buf.ByteBuf]) : byte_buf.ByteBuf
  (match (try-read-file path)
    [(OkIoBytes contents) contents]
    [(ErrIoBytes _) fallback]))

;: Append `contents` to the file at `path`, creating it when absent.
;:
;: Uses the platform append status path: non-truncating, create-if-missing,
;: and best-effort host append semantics.
(define (append-file [path : (& path str)] [contents : (& contents bytes)]) : unit
  (match (try-append-file path contents)
    [(OkIoUnit) unit]
    [(ErrIoUnit error) (panic (error-message error))]))

;: Return true when `path` exists and its byte contents are non-empty.
(define (file-nonempty? [path : (& path str)]) : bool
  (match (try-read-file path)
    [(OkIoBytes contents) (> (byte_buf.len contents) 0)]
    [(ErrIoBytes _) false]))

;: Return the owned buffer captured by a stdin read result.
(define (stdin-read-buffer [read : StdinRead]) : byte_buf.ByteBuf
  read.bytes)

;: Return true when a stdin read observed EOF after the read completed.
(define (stdin-read-eof? [read : (& read StdinRead)]) : bool
  read.eof)

;: Return the current sticky stdin EOF state without performing a read.
(define (stdin-at-eof?) : bool
  (stdin-eof?))

;: Read one stdin line without the trailing newline and report post-read EOF.
;:
;: The returned buffer is allocated in the active arena. Blank lines return an
;: empty buffer with `eof` false; end-of-file after the final unterminated line
;: returns that line's bytes with `eof` true.
(define (stdin-read-line) : StdinRead
  (let
    [bytes : byte_buf.ByteBuf (read-stdin-line)]
    (StdinRead bytes (stdin-eof?))))

;: Read up to `count` bytes from stdin and report post-read EOF.
(define (stdin-read-bytes [count : i64]) : StdinRead
  (let
    [bytes : byte_buf.ByteBuf (read-stdin-bytes count)]
    (StdinRead bytes (stdin-eof?))))

;: Write borrowed bytes to stdout without adding a newline.
(define (stdout-write [contents : (& contents bytes)]) : unit
  (let
    [status : i64
      (unsafe
        (write-bytes-fd-status 1 contents))]
    (if (= status io-status-ok)
      unit
      (platform-exit 134))))

;: Write borrowed bytes and a trailing newline to stdout.
(define (stdout-write-line [contents : (& contents bytes)]) : unit
  (let
    [newline : String "\n"]
    (begin
      (stdout-write contents)
      (stdout-write (byte_buf.str-as-bytes (& newline))))))

;: Flush stdout.
(define (stdout-flush) : unit
  (flush-stdout))

;: Write borrowed bytes to stderr without adding a newline.
(define (stderr-write [contents : (& contents bytes)]) : unit
  (let
    [status : i64
      (unsafe
        (write-bytes-fd-status 2 contents))]
    (if (= status io-status-ok)
      unit
      (platform-exit 134))))

;: Write borrowed bytes and a trailing newline to stderr.
(define (stderr-write-line [contents : (& contents bytes)]) : unit
  (let
    [newline : String "\n"]
    (begin
      (stderr-write contents)
      (stderr-write (byte_buf.str-as-bytes (& newline))))))

(test
  io-core-macros-prelude
  (let
    [zero : i64
      (if (> (stdlib.io.arg-count) 0)
        0
        0)]
    [value : i64 0]
    (begin
      (if (not (and (!= zero 0) (= (/ 100 zero) 100)))
        unit
        (begin
          (/ 1 0)
          unit))
      (if (or (= zero 0) (= (/ 100 zero) 100))
        unit
        (begin
          (/ 1 0)
          unit))
      (when (= zero 0) (set! value 11))
      (unless (!= zero 0) (set! value (+ value 31)))
      (if (= value 42)
        unit
        (begin
          (/ 1 0)
          unit)))))

;; Inline test coverage.
(cfg
  test
  (define (io-file) : String
    "tests/scratch/io_edges_file.txt"))

(cfg
  test
  (define (io-empty-file) : String
    "tests/scratch/io_edges_empty.txt"))

(cfg
  test
  (define (io-created-file) : String
    "tests/scratch/io_edges_created_"))

(cfg
  test
  (define (io-missing-file) : String
    "tests/scratch/io_edges_missing.txt"))

(cfg
  test
  (define (io-missing-parent-file) : String
    "tests/scratch/stdlib-inline-missing-parent/io_edges.txt"))

(cfg
  test
  (define (io-directory-path) : String
    "tests/scratch"))

(cfg
  test
  (define (io-edges-test-expect-try-read-ok [path : String] [expected : String]) : unit
    (match (try-read-file (& path))
      [(OkIoBytes contents)
        (test.assert-owned-string-eq
          (byte_buf.to-string contents)
          expected
          "try-read-file returned contents")]
      [(ErrIoBytes error) (panic (error-message error))])))

(cfg
  test
  (define (io-edges-test-expect-try-read-missing [path : String]) : unit
    (match (try-read-file (& path))
      [(OkIoBytes _) (panic "try-read-file unexpectedly read missing file")]
      [(ErrIoBytes error)
        (begin
          (test.assert-true
            (match (& error)
              [(IoNotFound _) true]
              [_ false])
            "missing read error kind")
          (test.assert-owned-string-eq
            (error-message error)
            (str_cat.str-cat "io: not found: " path)
            "missing read error render"))])))

(cfg
  test
  (define (io-edges-test-expect-try-write-ok
    [path : String]
    [contents : String]) : unit
    (match (try-write-file (& path) (byte_buf.str-as-bytes (& contents)))
      [(OkIoUnit) unit]
      [(ErrIoUnit error) (panic (error-message error))])))

(cfg
  test
  (define (io-edges-test-expect-try-read-error [path : String]) : unit
    (match (try-read-file (& path))
      [(OkIoBytes _) (panic "try-read-file unexpectedly succeeded")]
      [(ErrIoBytes _) unit])))

(cfg
  test
  (define (io-edges-test-expect-try-write-error [path : String]) : unit
    (let
      [contents : String "bad"]
      (match (try-write-file (& path) (byte_buf.str-as-bytes (& contents)))
        [(OkIoUnit) (panic "try-write-file unexpectedly succeeded")]
        [(ErrIoUnit _) unit]))))

(cfg
  test
  (define (io-edges-test-expect-try-append-error [path : String]) : unit
    (let
      [contents : String "bad"]
      (match (try-append-file (& path) (byte_buf.str-as-bytes (& contents)))
        [(OkIoUnit) (panic "try-append-file unexpectedly succeeded")]
        [(ErrIoUnit _) unit]))))

(cfg
  test
  (define (io-edges-test-try-file-exists? [path : (& path str)]) : ResultIoBool
    (try-file-exists? path)))

(cfg
  test
  (define (io-edges-test-missing-path [prefix : String]) : String
    (let
      [index : i64 0]
      [candidate : String (string.copy (& prefix))]
      [done : bool false]
      (begin
        (while (not done)
          (let
            [suffix : String (string.int->string index)]
            [path : String (str_cat.str-cat prefix suffix)]
            (match (io-edges-test-try-file-exists? path)
              [(OkIoBool exists)
                (if exists
                  (set! index (+ index 1))
                  (begin
                    (set! candidate path)
                    (set! done true)))]
              [(ErrIoBool error) (panic (error-message error))])))
        candidate))))

(cfg
  test
  (define (io-edges-test-read-file-or [path : String] [fallback : String]) : String
    (byte_buf.to-string (read-file-or (& path) (byte_buf.from-string fallback)))))

(cfg
  test
  (define (io-edges-test-file-nonempty? [path : String]) : bool
    (file-nonempty? (& path))))

(cfg
  test
  (define (io-edges-test-try-append-file [path : String] [contents : String]) : ResultIoUnit
    (try-append-file (& path) (byte_buf.str-as-bytes (& contents)))))

(cfg
  test
  (define (io-edges-test-append-file
    [path : (& path str)]
    [contents : (& contents str)]) : unit
    (append-file path (byte_buf.str-as-bytes contents))))

(cfg
  test
  (define (io-edges-test-expect-invalid-path [error : IoError]) : unit
    (begin
      (test.assert-true
        (match (& error)
          [(IoInvalidPath _) true]
          [_ false])
        "invalid path error kind")
      (test.assert-owned-string-eq
        (error-message error)
        "io: invalid path: "
        "invalid path error render"))))

(cfg
  test
  (test
    io-edges-api
    (io-edges-test-expect-try-read-missing (io-missing-file))
    (match (io-edges-test-try-file-exists? (io-missing-file))
      [(OkIoBool exists)
        (test.assert-false exists "missing file does not exist")]
      [(ErrIoBool error) (panic (error-message error))])
    (let
      [path : String ""]
      (match (try-read-file (& path))
        [(OkIoBytes _) (panic "empty path read should fail")]
        [(ErrIoBytes error) (io-edges-test-expect-invalid-path error)]))
    (let
      [path : String ""]
      [contents : String "bad"]
      (match (try-write-file (& path) (byte_buf.str-as-bytes (& contents)))
        [(OkIoUnit) (panic "empty path write should fail")]
        [(ErrIoUnit error) (io-edges-test-expect-invalid-path error)]))
    (let
      [path : String ""]
      [contents : String "bad"]
      (match (try-append-file (& path) (byte_buf.str-as-bytes (& contents)))
        [(OkIoUnit) (panic "empty path append should fail")]
        [(ErrIoUnit error) (io-edges-test-expect-invalid-path error)]))
    (io-edges-test-expect-try-read-error (io-directory-path))
    (io-edges-test-expect-try-write-error (io-missing-parent-file))
    (io-edges-test-expect-try-append-error (io-missing-parent-file))
    (test.assert-owned-string-eq
      (io-edges-test-read-file-or (io-missing-file) "fallback")
      "fallback"
      "missing file fallback")
    (test.assert-false
      (io-edges-test-file-nonempty? (io-missing-file))
      "missing file is not nonempty")
    (let
      [contents : String ""]
      (write-file (io-empty-file) (byte_buf.str-as-bytes (& contents))))
    (test.assert-false
      (io-edges-test-file-nonempty? (io-empty-file))
      "empty file is not nonempty")
    (io-edges-test-expect-try-write-ok (io-file) "alpha")
    (io-edges-test-expect-try-read-ok (io-file) "alpha")
    (test.assert-owned-string-eq
      (io-edges-test-read-file-or (io-file) "fallback")
      "alpha"
      "read existing file")
    (test.assert-true
      (io-edges-test-file-nonempty? (io-file))
      "written file is nonempty")
    (let
      [contents : String "-beta"]
      (match (io-edges-test-try-append-file (io-file) contents)
        [(OkIoUnit) unit]
        [(ErrIoUnit error) (panic (error-message error))]))
    (test.assert-owned-string-eq
      (byte_buf.to-string (read-file (io-file)))
      "alpha-beta"
      "append existing file")
    (let
      [created-file : String (io-edges-test-missing-path (io-created-file))]
      [contents : String "created"]
      (begin
        (io-edges-test-append-file created-file contents)
        (test.assert-owned-string-eq
          (byte_buf.to-string (read-file created-file))
          "created"
          "append creates missing file")))))

;; Inline test coverage.
(cfg
  test
  (define (handle-read-file) : String
    "target/io_file_handle_read.txt"))

(cfg
  test
  (define (handle-truncate-file) : String
    "target/io_file_handle_truncate.txt"))

(cfg
  test
  (define (handle-append-file) : String
    "target/io_file_handle_append.txt"))

(cfg
  test
  (define (handle-created-file-prefix) : String
    "target/io_file_handle_created_"))

(cfg
  test
  (define (handle-missing-file) : String
    "target/io_file_handle_missing.txt"))

(cfg
  test
  (define (io-handle-test-assert-ok-unit
    [result : ResultIoUnit]
    [message : String]) : unit
    (match result
      [(OkIoUnit) unit]
      [(ErrIoUnit error)
        (panic (str_cat.str-cat message (error-message error)))])))

(cfg
  test
  (define (io-handle-test-expect-open-ok
    [result : ResultIoFile]
    [message : String]) : FileHandle
    (match result
      [(OkIoFile handle) handle]
      [(ErrIoFile error)
        (panic (str_cat.str-cat message (error-message error)))])))

(cfg
  test
  (define (io-handle-test-assert-close-unsupported
    [result : ResultIoUnit]
    [message : String]) : unit
    (match result
      [(OkIoUnit)
        (panic (str_cat.str-cat message "close unexpectedly succeeded"))]
      [(ErrIoUnit error) (test.assert-true (error-unsupported? error) message)])))

(cfg
  test
  (define (io-handle-test-assert-unit-unsupported
    [result : ResultIoUnit]
    [operation : String]
    [message : String]) : unit
    (match result
      [(OkIoUnit)
        (panic (str_cat.str-cat message operation " unexpectedly succeeded"))]
      [(ErrIoUnit error) (test.assert-true (error-unsupported? error) message)])))

(cfg
  test
  (define (io-handle-test-assert-open-invalid
    [result : ResultIoFile]
    [message : String]) : unit
    (match result
      [(OkIoFile _)
        (panic (str_cat.str-cat message "open unexpectedly succeeded"))]
      [(ErrIoFile error) (test.assert-true (error-invalid-path? error) message)])))

(cfg
  test
  (define (io-handle-test-assert-open-not-found
    [result : ResultIoFile]
    [message : String]) : unit
    (match result
      [(OkIoFile _)
        (panic (str_cat.str-cat message "open unexpectedly succeeded"))]
      [(ErrIoFile error) (test.assert-true (error-not-found? error) message)])))

(cfg
  test
  (define (io-handle-test-assert-read-ok
    [result : ResultIoRead]
    [expected-bytes : String]
    [expected-eof : bool]
    [message : String]) : unit
    (match result
      [(OkIoRead read)
        (begin
          (test.assert-bool-eq
            read.eof
            expected-eof
            (str_cat.str-cat (string.copy (& message)) " eof"))
          (test.assert-owned-string-eq
            (byte_buf.to-string (file-read-bytes read))
            expected-bytes
            (str_cat.str-cat message " bytes")))]
      [(ErrIoRead error)
        (panic (str_cat.str-cat message (error-message error)))])))

(cfg
  test
  (define (io-handle-test-assert-read-unsupported
    [result : ResultIoRead]
    [message : String]) : unit
    (match result
      [(OkIoRead _)
        (panic (str_cat.str-cat message "read unexpectedly succeeded"))]
      [(ErrIoRead error) (test.assert-true (error-unsupported? error) message)])))

(cfg
  test
  (define (io-handle-test-assert-read-invalid
    [result : ResultIoRead]
    [message : String]) : unit
    (match result
      [(OkIoRead _)
        (panic (str_cat.str-cat message "read unexpectedly succeeded"))]
      [(ErrIoRead error) (test.assert-true (error-invalid-path? error) message)])))

(cfg
  test
  (define (io-handle-test-try-read-file [path : (& path str)]) : ResultIoBytes
    (try-read-file path)))

(cfg
  test
  (define (io-handle-test-try-file-exists? [path : (& path str)]) : ResultIoBool
    (try-file-exists? path)))

(cfg
  test
  (define (io-handle-test-missing-path [prefix : String]) : String
    (let
      [index : i64 0]
      [candidate : String (string.copy (& prefix))]
      [done : bool false]
      (begin
        (while (not done)
          (let
            [suffix : String (string.int->string index)]
            [path : String (str_cat.str-cat prefix suffix)]
            (match (io-handle-test-try-file-exists? path)
              [(OkIoBool exists)
                (if exists
                  (set! index (+ index 1))
                  (begin
                    (set! candidate path)
                    (set! done true)))]
              [(ErrIoBool error) (panic (error-message error))])))
        candidate))))

(cfg
  test
  (define (io-handle-test-try-write-file [path : String] [contents : String]) : ResultIoUnit
    (try-write-file (& path) (byte_buf.str-as-bytes (& contents)))))

(cfg
  test
  (define (io-handle-test-file-open [path : (& path str)] [mode : OpenMode]) : ResultIoFile
    (file-open path mode)))

(cfg
  test
  (define (io-handle-test-file-write
    [handle : (& handle FileHandle)]
    [contents : String]) : ResultIoUnit
    (file-write handle (byte_buf.str-as-bytes (& contents)))))

(cfg
  test
  (define (io-handle-test-assert-file-contents
    [path : (& path str)]
    [expected : String]
    [message : String]) : unit
    (match (io-handle-test-try-read-file path)
      [(OkIoBytes contents)
        (test.assert-owned-string-eq
          (byte_buf.to-string contents)
          expected
          message)]
      [(ErrIoBytes error)
        (panic (str_cat.str-cat message (error-message error)))])))

(cfg
  test
  (define (io-handle-test-assert-file-exists
    [path : (& path str)]
    [expected : bool]
    [message : String]) : unit
    (match (io-handle-test-try-file-exists? path)
      [(OkIoBool exists) (test.assert-bool-eq exists expected message)]
      [(ErrIoBool error)
        (panic (str_cat.str-cat message (error-message error)))])))

(cfg
  test
  (define (exercise-file-handles) : unit
    (let
      [read-handle : FileHandle
        (begin
          (io-handle-test-assert-ok-unit
            (io-handle-test-try-write-file (handle-read-file) "abcdef")
            "seed read handle file: ")
          (io-handle-test-expect-open-ok
            (io-handle-test-file-open (handle-read-file) OpenRead)
            "open read: "))]
      (begin
        (io-handle-test-assert-read-invalid
          (file-read-chunk (& read-handle) -1)
          "negative read count returns invalid path")
        (io-handle-test-assert-read-ok
          (file-read-chunk (& read-handle) 0)
          ""
          false
          "zero read keeps current eof")
        (io-handle-test-assert-read-ok
          (file-read-chunk (& read-handle) 2)
          "ab"
          false
          "first fixed chunk")
        (io-handle-test-assert-read-ok
          (file-read-chunk (& read-handle) 3)
          "cde"
          false
          "second fixed chunk")
        (io-handle-test-assert-read-ok
          (file-read-chunk (& read-handle) 10)
          "f"
          false
          "short read before eof")
        (io-handle-test-assert-read-ok
          (file-read-chunk (& read-handle) 10)
          ""
          true
          "empty read observes eof")
        (io-handle-test-assert-read-ok
          (file-read-chunk (& read-handle) 10)
          ""
          true
          "eof remains sticky")
        (io-handle-test-assert-ok-unit
          (unsafe
            (file-seek (& read-handle) 3))
          "seek after eof: ")
        (io-handle-test-assert-read-ok
          (file-read-chunk (& read-handle) 0)
          ""
          false
          "seek clears eof")
        (io-handle-test-assert-read-ok
          (file-read-chunk (& read-handle) 2)
          "de"
          false
          "read from the requested offset")
        (let
          [closed : i64 read-handle.token]
          (io-handle-test-assert-ok-unit
            (file-close read-handle)
            "close read handle: ")
          ;; A moved handle cannot be named again in safe code; its retained
          ;; token stands in for a double close or use after close.
          (io-handle-test-assert-stale
            closed
            "operations and double close after close return unsupported"))
        (io-handle-test-assert-read-unsupported
          (file-read-chunk (& (io-handle-test-forge 999)) 1)
          "invalid read handle returns unsupported")
        (io-handle-test-assert-close-unsupported
          (file-close (io-handle-test-forge 999))
          "invalid handle returns unsupported")
        (io-handle-test-assert-unit-unsupported
          (io-handle-test-file-write (& (io-handle-test-forge 999)) "x")
          "write"
          "invalid write handle returns unsupported")
        (io-handle-test-assert-unit-unsupported
          (file-flush (& (io-handle-test-forge 999)))
          "flush"
          "invalid flush handle returns unsupported")
        (io-handle-test-assert-open-not-found
          (io-handle-test-file-open (handle-missing-file) OpenRead)
          "missing read open")
        (io-handle-test-assert-open-invalid
          (io-handle-test-file-open "" OpenRead)
          "empty path open")
        (io-handle-test-assert-ok-unit
          (io-handle-test-try-write-file (handle-truncate-file) "payload")
          "seed truncate file: ")
        (let
          [truncate-handle : FileHandle
            (io-handle-test-expect-open-ok
              (io-handle-test-file-open
                (handle-truncate-file)
                OpenWriteTruncate)
              "open truncate: ")]
          (begin
            (io-handle-test-assert-read-unsupported
              (file-read-chunk (& truncate-handle) 1)
              "write-only handle read returns unsupported")
            (io-handle-test-assert-ok-unit
              (io-handle-test-file-write (& truncate-handle) "alpha")
              "write truncate alpha: ")
            (io-handle-test-assert-ok-unit
              (io-handle-test-file-write (& truncate-handle) "")
              "write truncate empty chunk: ")
            (io-handle-test-assert-ok-unit
              (io-handle-test-file-write (& truncate-handle) "-beta")
              "write truncate beta: ")
            (io-handle-test-assert-ok-unit
              (file-flush (& truncate-handle))
              "flush truncate handle: ")
            (let
              [closed : i64 truncate-handle.token]
              (io-handle-test-assert-ok-unit
                (file-close truncate-handle)
                "close truncate handle: ")
              (io-handle-test-assert-stale
                closed
                "write and flush after close return unsupported"))
            (io-handle-test-assert-file-contents
              (handle-truncate-file)
              "alpha-beta"
              "truncate writes replace existing file")))
        (io-handle-test-assert-ok-unit
          (io-handle-test-try-write-file (handle-truncate-file) "readonly")
          "seed read-only write test file: ")
        (let
          [read-only-handle : FileHandle
            (io-handle-test-expect-open-ok
              (io-handle-test-file-open (handle-truncate-file) OpenRead)
              "open read-only for write test: ")]
          (begin
            (io-handle-test-assert-unit-unsupported
              (io-handle-test-file-write (& read-only-handle) "x")
              "write"
              "read-only handle write returns unsupported")
            (io-handle-test-assert-unit-unsupported
              (file-flush (& read-only-handle))
              "flush"
              "read-only handle flush returns unsupported")
            (io-handle-test-assert-ok-unit
              (file-close read-only-handle)
              "close read-only handle: ")))
        (io-handle-test-assert-ok-unit
          (io-handle-test-try-write-file (handle-append-file) "seed")
          "seed append file: ")
        (let
          [append-handle : FileHandle
            (io-handle-test-expect-open-ok
              (io-handle-test-file-open (handle-append-file) OpenWriteAppend)
              "open append existing: ")]
          (begin
            (io-handle-test-assert-ok-unit
              (io-handle-test-file-write (& append-handle) "-tail")
              "write append tail: ")
            ;; Win32 append handles have FILE_APPEND_DATA access only.
            (cfg
              windows
              unit
              (io-handle-test-assert-ok-unit
                (file-flush (& append-handle))
                "flush append handle: "))
            (io-handle-test-assert-ok-unit
              (file-close append-handle)
              "close append handle: ")
            (io-handle-test-assert-file-contents
              (handle-append-file)
              "seed-tail"
              "append mode writes at end of file")))
        (let
          [created-path : String
            (io-handle-test-missing-path (handle-created-file-prefix))]
          [created-handle : FileHandle
            (io-handle-test-expect-open-ok
              (io-handle-test-file-open created-path OpenWriteAppend)
              "open append create: ")]
          (begin
            (io-handle-test-assert-ok-unit
              (io-handle-test-file-write (& created-handle) "created")
              "write append-created file: ")
            (cfg
              windows
              unit
              (io-handle-test-assert-ok-unit
                (file-flush (& created-handle))
                "flush created handle: "))
            (io-handle-test-assert-ok-unit
              (file-close created-handle)
              "close created handle: ")
            (io-handle-test-assert-file-exists
              created-path
              true
              "append mode creates a missing file")
            (io-handle-test-assert-file-contents
              created-path
              "created"
              "append-created file contains written bytes")))))))

(cfg
  test
  (define (exercise-file-handle-reuse) : unit
    (let
      [i : i64 0]
      (begin
        (io-handle-test-assert-ok-unit
          (io-handle-test-try-write-file (handle-read-file) "reuse")
          "seed reusable handle file: ")
        (while (< i 1100)
          (let
            [handle : FileHandle
              (io-handle-test-expect-open-ok
                (io-handle-test-file-open (handle-read-file) OpenRead)
                "reopen reusable read handle: ")]
            (begin
              (io-handle-test-assert-ok-unit
                (file-close handle)
                "close reusable handle: ")
              (set! i (+ i 1)))))
        unit))))

(cfg
  test
  (define (handle-stale-file) : String
    "target/io_file_handle_stale.txt"))

;; Tests rebuild a handle from a retained raw token, as unsafe code could.
(cfg
  test
  (define (io-handle-test-forge [token : i64]) : FileHandle
    (FileHandle token)))

;; Every operation through `stale` must fail as a closed handle while
;; `current` is open, without touching `current`'s file.
(cfg
  test
  (define (io-handle-test-assert-stale
    [stale : i64]
    [message : (& message str)]) : unit
    (test.assert-false
      (unsafe
        (io_core.io-file-acquire! stale))
      (string.copy message))
    (io-handle-test-assert-read-unsupported
      (file-read-chunk (& (io-handle-test-forge stale)) 1)
      (string.copy message))
    (io-handle-test-assert-unit-unsupported
      (io-handle-test-file-write (& (io-handle-test-forge stale)) "stale")
      "write"
      (string.copy message))
    (io-handle-test-assert-unit-unsupported
      (file-flush (& (io-handle-test-forge stale)))
      "flush"
      (string.copy message))
    (io-handle-test-assert-close-unsupported
      (file-close (io-handle-test-forge stale))
      (string.copy message))))

;; A retained token keeps failing after its slot is reused: 1,100 opens visit
;; every slot, and no stale operation reaches the later file.
(cfg
  test
  (define (exercise-stale-file-handle-token) : unit
    (io-handle-test-assert-ok-unit
      (io-handle-test-try-write-file (handle-stale-file) "")
      "seed stale handle file: ")
    (let
      [first : FileHandle
        (io-handle-test-expect-open-ok
          (io-handle-test-file-open (handle-stale-file) OpenWriteAppend)
          "open stale handle: ")]
      [stale : i64 first.token]
      [reused : i64 0]
      [i : i64 0]
      (io-handle-test-assert-ok-unit (file-close first) "close stale handle: ")
      (while (< i 1100)
        (let
          [current : FileHandle
            (io-handle-test-expect-open-ok
              (io-handle-test-file-open (handle-stale-file) OpenWriteAppend)
              "open reused handle: ")]
          (when
            (=
              (io_core.io-file-token-slot current.token)
              (io_core.io-file-token-slot stale))
            (+= reused 1))
          (io-handle-test-assert-stale stale "stale token fails as closed")
          (io-handle-test-assert-ok-unit
            (file-flush (& current))
            "current handle survives stale operations: ")
          (io-handle-test-assert-ok-unit
            (file-close current)
            "current handle closes once: "))
        (+= i 1))
      (test.assert-true (> reused 0) "a later open reused the stale slot")
      (io-handle-test-assert-file-contents
        (handle-stale-file)
        ""
        "stale writes never reached a later file"))))

;; The last generation retires its slot instead of wrapping to a value a
;; stale token could carry.
(cfg
  test
  (unsafe
    (define (exercise-file-handle-generation-retirement) : unit
      (let
        [handle : FileHandle
          (io-handle-test-expect-open-ok
            (io-handle-test-file-open (handle-stale-file) OpenRead)
            "open retirement handle: ")]
        [raw : i64 (io_core.io-file-token-slot handle.token)]
        [last : i64
          (+ (* io_core.io-file-max-generation io_core.io-file-handle-cap) raw)]
        (unsafe
          (io_core.io-file-i64-set!
            (io_core.io-file-generations-ptr)
            raw
            io_core.io-file-max-generation))
        (io-handle-test-assert-stale
          handle.token
          "superseded generation fails as closed")
        (test.assert-true
          (unsafe
            (if (io_core.io-file-acquire! last)
              (begin
                (io_core.io-file-set-state! raw io_core.io-file-open)
                true)
              false))
          "last generation is live")
        (io-handle-test-assert-ok-unit
          (file-close (io-handle-test-forge last))
          "close last generation: ")
        (test.assert-i64-eq
          (unsafe
            (atomic-load (ptr-offset (io_core.io-file-states-ptr) raw)))
          io_core.io-file-retired
          "closing the last generation retires its slot")
        (io-handle-test-assert-stale last "retired generation fails as closed")
        ;; The superseded owner's cleanup cannot reach the retired slot.
        (cleanup-file-handle handle)
        ;; Return the slot so later tests in this process keep full capacity.
        (unsafe
          (io_core.io-file-i64-set! (io_core.io-file-generations-ptr) raw 0))
        (unsafe
          (io_core.io-file-set-state! raw io_core.io-file-free))))))

(cfg
  test
  (test
    io-file-handle-api
    (begin
      (exercise-file-handles)
      (exercise-file-handle-reuse)
      (exercise-stale-file-handle-token)
      (unsafe
        (exercise-file-handle-generation-retirement))
      (cfg
        windows
        (unsafe
          (exercise-windows-file-errors))
        unit))))

;; The embedded stdlib strips declarations with an outer `cfg test`.
(cfg
  test
  (cfg
    windows
    (unsafe
      (extern (io-test-set-handle-information
        [handle : i64]
        [mask : i32]
        [flags : i32]) : i32 (:symbol "SetHandleInformation")))))

(cfg
  test
  (cfg
    windows
    (unsafe
      (define (exercise-windows-file-errors) : unit
        (let
          [handle : FileHandle
            (io-handle-test-expect-open-ok
              (io-handle-test-file-open (handle-read-file) OpenRead)
              "open read-only fixture: ")]
          [native : i64
            (unsafe
              (io_core.io-file-i64-ref
                (io_core.io-file-fds-ptr)
                (io_core.io-file-token-slot handle.token)))]
          [writer : FileHandle
            (io-handle-test-expect-open-ok
              (io-handle-test-file-open (handle-read-file) OpenWriteTruncate)
              "open write-only fixture: ")]
          [write-fd : i64
            (unsafe
              (io_core.io-file-i64-ref
                (io_core.io-file-fds-ptr)
                (io_core.io-file-token-slot writer.token)))]
          [buffer : (__tl_dyn-array u8) (__tl_make-array u8 1)]
          [protect-from-close : i32 (cast 2 : i32)]
          ;; Bypass the v1 mode checks to test Win32 failures with valid handles.
          (set-error-code 2)
          (test.assert-i64-eq
            (unsafe
              (platform-read write-fd (array-ptr buffer) 1))
            -1
            "ReadFile rejects write-only access")
          (test.assert-i64-eq
            (last-error-code)
            13
            "ReadFile maps access denied")
          (set-error-code 2)
          (test.assert-i64-eq
            (unsafe
              (platform-write native (array-const-ptr buffer) 1))
            -1
            "WriteFile rejects read-only access")
          (test.assert-i64-eq
            (last-error-code)
            13
            "WriteFile maps access denied")
          (set-error-code 2)
          (test.assert-i64-eq
            (unsafe
              (platform-flush native))
            -1
            "FlushFileBuffers rejects read-only access")
          (test.assert-i64-eq
            (last-error-code)
            5
            "FlushFileBuffers reports access denied")
          (io-handle-test-assert-ok-unit
            (file-close writer)
            "close write-only fixture: ")
          ;; Protect a real HANDLE so the test can close it after checking retirement.
          (test.assert-i32-eq
            (unsafe
              (io-test-set-handle-information
                native
                protect-from-close
                protect-from-close))
            (cast 1 : i32)
            "protect test handle from close")
          (set-error-code 2)
          (let
            [closed : i64 handle.token]
            [failed-close : ResultIoUnit (file-close handle)]
            [second-close : ResultIoUnit
              (file-close (io-handle-test-forge closed))]
            (test.assert-i32-eq
              (unsafe
                (io-test-set-handle-information
                  native
                  protect-from-close
                  (cast 0 : i32)))
              (cast 1 : i32)
              "remove close protection from test handle")
            (test.assert-i64-eq
              (unsafe
                (platform-close native))
              0
              "close test handle")
            (match failed-close
              [(ErrIoUnit (IoSystemCode code _))
                (test.assert-i64-eq
                  code
                  6
                  "protected CloseHandle reports invalid host handle")]
              [(ErrIoUnit error) (panic (error-message error))]
              [(OkIoUnit) (panic "protected CloseHandle reported success")])
            (io-handle-test-assert-close-unsupported
              second-close
              "failed close retired the slot")
            (test.assert-i64-eq
              (unsafe
                (io_core.io-file-i64-ref
                  (io_core.io-file-fds-ptr)
                  (io_core.io-file-token-slot closed)))
              0
              "retired slot dropped the native handle"))
          (let
            [reopened : FileHandle
              (io-handle-test-expect-open-ok
                (io-handle-test-file-open (handle-read-file) OpenRead)
                "reopen after failed close: ")]
            (io-handle-test-assert-ok-unit
              (file-close reopened)
              "close reopened file: ")))))))

(cfg
  test
  (test
    io-access-status
    (cfg
      windows
      (let
        [missing-file : String (io-missing-file)]
        [missing-parent-file : String (io-missing-parent-file)]
        [existing-file : String "tests/scratch/io_windows_access_file.txt"]
        [contents : String "access"]
        (begin
          (write-file existing-file (byte_buf.str-as-bytes (& contents)))
          (test.assert-i64-eq
            (file-exists-status existing-file)
            0
            "windows access existing file succeeds")
          (test.assert-i64-eq
            (file-exists-status missing-file)
            2
            "windows access missing file in existing parent reports ERROR_FILE_NOT_FOUND")
          (test.assert-i64-eq
            (file-exists-status (string.copy missing-parent-file))
            3
            "windows access missing path prefix reports ERROR_PATH_NOT_FOUND")
          (test.assert-false
            (file-exists? missing-parent-file)
            "windows missing path prefix does not exist")))
      (begin
        (test.assert-true
          (status-expected-absence? 2)
          "linux access not-found remains absence")
        (test.assert-false
          (status-expected-absence? 3)
          "linux access code 3 is not absence")))))