;# Bounded synchronous Windows hosts-file snapshot, with injectable file and directory operations.
(import stdlib.byte_buf)
(import stdlib.net.resolver_config as config)
(import stdlib.string)
(cfg windows (import stdlib.io))
(cfg windows (import stdlib.fs_rooted_windows as rooted))

;: A counted System32 path with a single trailing NUL.
(defenum WidePath
  (PathOk (__tl_dyn-array u16))
  (PathError i64))

;: Preserve opaque UTF-16 directory units and append the ASCII relative suffix.
(define (system-path
  [tail : (& str)]
  [directory : (-> (&mut (__tl_dyn-array u16)) u32)]
  [last-error : (-> u32)]) : WidePath
  (let
    [n : i64 (string.string-length tail)]
    [capacity : i64 260]
    (when (or (< n 1) (> n 32765)) (return (PathError 206)))
    (while true
      (let
        [buf : (__tl_dyn-array u16) (__tl_make-array u16 capacity)]
        [i : i64 0]
        ;; A missing terminator in a successful response must be detectable.
        (while (< i capacity)
          (set! (array-ref buf i) (cast 65535 : u16))
          (set! i (+ i 1)))
        (let
          [count : i64 (cast (directory (&mut buf)) : i64)]
          (when (= count 0) (return (PathError (cast (last-error) : i64))))
          (when (> count (- 32767 n)) (return (PathError 206)))
          (if (>= count capacity)
            ;; Retry once at the final permitted directory capacity. This
            ;; also makes progress when the result equals the old capacity.
            (let
              [next : i64 (- 32767 n)]
              (when (>= capacity next) (return (PathError 206)))
              (set! capacity next))
            (let
              [out : (__tl_dyn-array u16) (__tl_make-array u16 (+ count n 1))]
              (when (> (+ count n 1) 32767) (return (PathError 206)))
              (when (!= (array-ref buf count) 0) (return (PathError 13)))
              (set! i 0)
              (while (< i count)
                (when (= (array-ref buf i) 0) (return (PathError 13)))
                (set! (array-ref out i) (array-ref buf i))
                (set! i (+ i 1)))
              (set! i 0)
              (while (< i n)
                (let
                  [ch : char (string.string-ref tail i)]
                  (when
                    (or (= ch '\0') (> (cast ch : i64) 127))
                    (return (PathError 13)))
                  (set! (array-ref out (+ count i)) (cast ch : u16)))
                (set! i (+ i 1)))
              (return (PathOk out)))))))
    (PathError 206)))

;: Safe-sized operation seams preserve the native handle and signed size hint.
(defstruct FileOps
  (directory (-> (&mut (__tl_dyn-array u16)) u32))
  (open (-> (& (__tl_dyn-array u16)) u32 u32 i64 u32 u32 i64 i64))
  (kind (-> i64 u32))
  (size (-> i64 (&mut i64) bool))
  (read (-> i64 (&mut bytes) i64))
  (close (-> i64 bool))
  (last-error (-> u32)))

;: Report a host failure without retaining a path or input bytes.
(define (failure [code : i64]) : config.HostsSnapshotResult
  (HostsSnapshotErr
    (config.ConfigError (ConfigWindowsHosts) 0 0 (ConfigUnavailable) code)))

;: Close the handle in the caller, including every early failure from this loop.
(define (read-open!
  [ops : (& FileOps)]
  [handle : i64]
  [out : (&mut byte_buf.ByteBuf)]) : config.ConfigStatus
  (let
    [kind : u32 (ops.kind handle)]
    [size : i64 0]
    (when
      (!= kind 1)
      (return
        (ConfigInvalid
          (config.ConfigError
            (ConfigWindowsHosts)
            0
            0
            (ConfigUnavailable)
            (if (= kind 0)
              (cast (ops.last-error) : i64)
              50)))))
    (when
      (not (ops.size handle (&mut size)))
      (return
        (ConfigInvalid
          (config.ConfigError
            (ConfigWindowsHosts)
            0
            0
            (ConfigUnavailable)
            (cast (ops.last-error) : i64)))))
    (when
      (< size 0)
      (return
        (ConfigInvalid
          (config.ConfigError (ConfigWindowsHosts) 0 0 (ConfigUnavailable) 13))))
    (when
      (> size 1048576)
      (return
        (ConfigInvalid
          (config.error-at (ConfigWindowsHosts) 0 1048576 (ConfigFileTooLarge)))))
    ;; Probe for growth after an admitted size hint.
    (let
      [probe : byte_buf.ByteBuf (byte_buf.with-capacity 1)]
      [used : i64 0]
      (set! probe.len 1)
      (set! out.len 1048576)
      (while true
        (let
          [count : i64
            (if (= used 1048576)
              1
              (if (< used 1040384)
                8192
                (- 1048576 used)))]
          [got : i64
            (if (= used 1048576)
              (ops.read handle (byte_buf.as-mut-bytes (&mut probe)))
              (ops.read
                handle
                (byte_buf.bytes-mut-slice-view
                  (byte_buf.as-mut-bytes out)
                  used
                  count)))]
          (when
            (< got 0)
            (return
              (ConfigInvalid
                (config.ConfigError
                  (ConfigWindowsHosts)
                  0
                  used
                  (ConfigUnavailable)
                  (cast (ops.last-error) : i64)))))
          (when
            (> got count)
            (return
              (ConfigInvalid
                (config.ConfigError
                  (ConfigWindowsHosts)
                  0
                  used
                  (ConfigUnavailable)
                  13))))
          (when (= got 0) (set! out.len used) (return (ConfigValid)))
          (when
            (= used 1048576)
            (return
              (ConfigInvalid
                (config.error-at
                  (ConfigWindowsHosts)
                  0
                  used
                  (ConfigFileTooLarge)))))
          (set! used (+ used got))))))
  (ConfigValid))

;: Parse only after EOF and a successful close. Primary failures survive cleanup.
(define (load-with [ops : (& FileOps)]) : config.HostsSnapshotResult
  (match (system-path "\\drivers\\etc\\hosts" ops.directory ops.last-error)
    [(PathError code) (failure code)]
    [(PathOk path)
      (let
        [out : byte_buf.ByteBuf (byte_buf.with-capacity 1048576)]
        [handle : i64
          (ops.open
            (& path)
            (cast 0x80000000 : u32)
            (cast 7 : u32)
            0
            (cast 3 : u32)
            (cast 0x08000000 : u32)
            0)]
        (when (= handle -1) (return (failure (cast (ops.last-error) : i64))))
        (let
          [status : config.ConfigStatus (read-open! ops handle (&mut out))]
          [closed : bool (ops.close handle)]
          (match status
            [(ConfigInvalid e) (HostsSnapshotErr e)]
            [_
              (if closed
                (match (config.parse-hosts (byte_buf.as-bytes (& out)))
                  [(HostsSnapshotErr e)
                    (HostsSnapshotErr
                      (config.ConfigError
                        (ConfigWindowsHosts)
                        e.line
                        e.offset
                        e.kind
                        e.host-code))]
                  [(HostsSnapshotOk data) (HostsSnapshotOk data)])
                (failure (cast (ops.last-error) : i64)))])))]))

(cfg
  windows
  (unsafe
    (extern (directory-w [buffer : (MutPtr u16)] [capacity : u32]) : u32 (:symbol "GetSystemDirectoryW"))))

(cfg
  windows
  (unsafe
    (extern (size-ex [handle : i64] [size : (MutPtr i64)]) : i32 (:symbol "GetFileSizeEx"))))

(cfg
  windows
  (define (directory [buffer : (&mut (__tl_dyn-array u16))]) : u32
    (unsafe
      (directory-w
        (__tl_array-data (deref buffer))
        (cast (array-length (deref buffer)) : u32)))))

(cfg
  windows
  (define (last-error) : u32
    (cast (io.io-win-get-last-error) : u32)))

(cfg
  windows
  (define (load-system) : config.HostsSnapshotResult
    (let
      [ops : FileOps
        (FileOps
          directory
          (lambda ([path : (& (__tl_dyn-array u16))]
            [access : u32]
            [share : u32]
            [security : i64]
            [disposition : u32]
            [flags : u32]
            [template : i64]) : i64
            (unsafe
              (rooted.open-wide
                (ptr-cast (__tl_array-data (deref path)) : (Ptr u16))
                access
                share
                security
                disposition
                flags
                template)))
          (lambda ([handle : i64]) : u32
            (unsafe
              (rooted.file-type handle)))
          (lambda ([handle : i64] [size : (&mut i64)]) : bool
            (let
              [hint : i64 0]
              [ok : bool
                (unsafe
                  (!= (size-ex handle (ptr-addr-of hint)) 0))]
              (set! (deref size) hint)
              ok))
          (lambda ([handle : i64] [buffer : (&mut bytes)]) : i64
            (let
              [got : i32 (cast 0 : i32)]
              (if (=
                (unsafe
                  (io.io-win-read-file
                    handle
                    (byte_buf.bytes-mut-data buffer)
                    (cast (byte_buf.bytes-mut-length buffer) : i32)
                    (ptr-addr-of got)
                    0))
                0)
                -1
                (cast got : i64))))
          (lambda ([handle : i64]) : bool
            (unsafe
              (!= (io.io-win-close-handle handle) 0)))
          last-error)]
      (load-with (& ops)))))