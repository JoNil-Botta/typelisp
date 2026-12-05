;; Live Windows registry trust stores through the ntdll-only adapter.
(import stdlib.byte_buf)
(import stdlib.byte_le as le)
(import stdlib.byte_reader)
(cfg windows (import stdlib.io))
(import stdlib.iterator)
(import stdlib.string)
(cfg windows (import stdlib.x509_trust as trust))
(cfg windows (import stdlib.x509_trust_windows as windows))
(cfg windows (import stdlib.x509_trust_windows_host as host))

;; Translate a PE RVA using the file-backed portions of the section table.
(define (file-offset
  [image : (& byte_buf.ByteBuf)]
  [sections : i64]
  [count : i64]
  [rva : i64]
  [width : i64]) : i64
  (for [index (iterator.range 0 count)]
    (let
      [section : i64 (+ sections (* 40 index))]
      [displacement : i64 (- rva (le.read-u32 (& image.slots) (+ section 12)))]
      [size : i64 (le.read-u32 (& image.slots) (+ section 16))]
      [offset : i64
        (+ (le.read-u32 (& image.slots) (+ section 20)) displacement)]
      (when
        (and
          (byte_reader.range-present? size displacement width)
          (byte_reader.range-present? image.len offset width))
        (return offset))))
  -1)

(define (name-at?
  [image : (& byte_buf.ByteBuf)]
  [offset : i64]
  [name : (& str)]) : bool
  (let
    [length : i64 (string.string-length name)]
    (unless
      (byte_reader.range-present? image.len offset (+ length 1))
      (return false))
    (for [i (iterator.range 0 length)]
      (let
        [raw : i64 (le.byte-le-at (& image.slots) (+ offset i))]
        [lower : i64
          (if (and (>= raw 65) (<= raw 90))
            (+ raw 32)
            raw)]
        (unless (= lower (cast (string.char-at name i) : i64)) (return false))))
    (= (le.byte-le-at (& image.slots) (+ offset length)) 0)))

;; Check this fixture's direct imports. The OS may load dependencies of the
;; system DLLs itself. The executable must import exactly kernel32 and ntdll.
(define (audited-pe? [image : (& byte_buf.ByteBuf)]) : bool
  (unless (>= image.len 64) (return false))
  (let
    [pe : i64 (le.read-u32 (& image.slots) 60)]
    (unless (byte_reader.range-present? image.len pe 152) (return false))
    (unless
      (and
        (= (le.read-u32 (& image.slots) pe) 0x4550)
        (= (le.read-u16 (& image.slots) (+ pe 24)) 0x20b))
      (return false))
    (let
      [count : i64 (le.read-u16 (& image.slots) (+ pe 6))]
      [sections : i64 (+ pe 24 (le.read-u16 (& image.slots) (+ pe 20)))]
      (unless
        (byte_reader.range-present? image.len sections (* count 40))
        (return false))
      (let
        [rva : i64 (le.read-u32 (& image.slots) (+ pe 144))]
        [table : i64 (file-offset image sections count rva 60)]
        (when (< table 0) (return false))
        (let
          [first : i64
            (file-offset
              image
              sections
              count
              (le.read-u32 (& image.slots) (+ table 12))
              1)]
          [second : i64
            (file-offset
              image
              sections
              count
              (le.read-u32 (& image.slots) (+ table 32))
              1)]
          (for [i (iterator.range (+ table 40) (+ table 60))]
            (unless (= (le.byte-le-at (& image.slots) i) 0) (return false)))
          (or
            (and
              (name-at? image first "kernel32.dll")
              (name-at? image second "ntdll.dll"))
            (and
              (name-at? image first "ntdll.dll")
              (name-at? image second "kernel32.dll"))))))))

(define (main) : i64
  (cfg
    windows
    (begin
      (unless
        (audited-pe? (& (io.read-file (io.arg 0))))
        (io.println "Unexpected Windows trust-store PE imports")
        (return 3))
      (match (windows.system-anchors
        (& (host.host-registry))
        (trust.default-limits))
        ;; Every anchor passed the strict DER parser while loading.
        [(windows.SystemOk loaded)
          (if (> (trust.count (& loaded.anchors)) 0)
            42
            1)]
        [(windows.SystemErr error _)
          (io.println "{}" (trust.error-message (& error)))
          2]))
    42))