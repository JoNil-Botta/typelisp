;# Host symlink text, shared by the CLI's own image path and toolchain
;# discovery's symlink-free canonicalization; imports only stdlib.
(cfg (not windows) (import stdlib.io))

;: The target text of the symlink at `path` (Linux `readlink`), or empty
;: when `path` is not a symlink or its target exceeds 4095 bytes.
(cfg
  (not windows)
  (define (read-link [path : (& str)]) : String
    (let
      [name : (__tl_dyn-array u8) (io.c-string path)]
      [capacity : i64 4096]
      [bytes : (__tl_dyn-array u8) (__tl_make-array u8 capacity)]
      [size : i64
        (unsafe
          (syscall
            89
            (io.linux-ptr-arg (ptr-cast (__tl_array-data name) : (Ptr u8)))
            (io.linux-ptr-arg (ptr-cast (__tl_array-data bytes) : (Ptr u8)))
            capacity))]
      (if (or (<= size 0) (>= size capacity))
        ""
        (unsafe
          (string-from-bytes (ptr-cast (__tl_array-data bytes) : (Ptr u8)) size))))))

;: Windows has no POSIX symlink text here; nothing resolves.
(cfg
  windows
  (define (read-link [_path : (& str)]) : String
    ""))