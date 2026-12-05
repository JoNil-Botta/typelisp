;# Live Windows registry adapter for `x509_trust_windows`, through ntdll only.
;#
;# `host-registry` returns a `x509_trust_windows.Registry` that opens keys
;# read-only with `NtOpenKeyEx` (KEY_READ), lists subkeys with `NtEnumerateKey`,
;# reads values with `NtQueryValueKey` and closes every opened key exactly once
;# with `NtClose`. The current user's hive path comes from
;# `RtlFormatCurrentUserKeyPath`, freed with `RtlFreeUnicodeString`; no SID is
;# assumed. No Crypt32, advapi32 or Schannel code is called or loaded. Subkey
;# names must be ASCII; any other name fails the store. Windows only.
;#
;# ```typelisp
;# (import stdlib.x509_trust as trust)
;# (import stdlib.x509_trust_windows as windows)
;# (cfg windows (import stdlib.x509_trust_windows_host as host))
;# (define (main) : i64
;#   (cfg windows
;#     (match (windows.system-anchors (& (host.host-registry)) (trust.default-limits))
;#       [(windows.SystemOk _) 42]
;#       [(windows.SystemErr _ _) 42])
;#     42))
;# ```
(cfg windows (import stdlib.byte_buf))
(cfg windows (import stdlib.iterator))
(cfg windows (import stdlib.string))
(cfg windows (import stdlib.vector))
(cfg windows (import stdlib.x509_trust_windows as windows))
(cfg windows (import (vector.vector String) as strings))

;: x64 `UNICODE_STRING`: byte lengths and a UTF-16 buffer address.
(defstruct NtUnicodeString
  (length u16)
  (maximum-length u16)
  (buffer i64))

;: x64 `OBJECT_ATTRIBUTES` for an absolute registry object name.
(defstruct NtObjectAttributes
  (length u32)
  (root-directory i64)
  (object-name i64)
  (attributes u32)
  (security-descriptor i64)
  (security-quality-of-service i64))

(cfg
  windows
  (unsafe
    (extern (nt-open-key-ex
      [key-handle : (MutPtr i64)]
      [desired-access : u32]
      [object-attributes : (MutPtr NtObjectAttributes)]
      [open-options : u32]) : i32 (:symbol "NtOpenKeyEx"))))

(cfg
  windows
  (unsafe
    (extern (nt-enumerate-key
      [key-handle : i64]
      [index : u32]
      [information-class : u32]
      [information : (MutPtr u8)]
      [length : u32]
      [result-length : (MutPtr u32)]) : i32 (:symbol "NtEnumerateKey"))))

(cfg
  windows
  (unsafe
    (extern (nt-query-value-key
      [key-handle : i64]
      [value-name : (MutPtr NtUnicodeString)]
      [information-class : u32]
      [information : (MutPtr u8)]
      [length : u32]
      [result-length : (MutPtr u32)]) : i32 (:symbol "NtQueryValueKey"))))

(cfg
  windows
  (unsafe
    (extern (nt-close [handle : i64]) : i32 (:symbol "NtClose"))))

(cfg
  windows
  (unsafe
    (extern (rtl-format-current-user-key-path [path : (MutPtr NtUnicodeString)]) : i32 (:symbol "RtlFormatCurrentUserKeyPath"))))

(cfg
  windows
  (unsafe
    (extern (rtl-free-unicode-string [text : (MutPtr NtUnicodeString)]) : unit (:symbol "RtlFreeUnicodeString"))))

;: `KEY_READ` access mask.
(define key-read : u32
  (cast 0x20019 : u32))

;: `OBJ_CASE_INSENSITIVE` object attribute.
(define object-case-insensitive : u32
  (cast 0x40 : u32))

;: Enumeration buffer: KEY_BASIC_INFORMATION plus a 255-unit key name.
(define enumerate-buffer-bytes : i64
  1024)

;: First value query buffer; larger values are read with one exact retry.
(define value-buffer-bytes : i64
  4096)

;: Little-endian u32 at `offset` of a native buffer.
(define (buffer-u32 [buffer : (& (__tl_dyn-array u8))] [offset : i64]) : i64
  (let
    [out : i64 0]
    (for [index (iterator.range 0 4)]
      (set!
        out
        (bit-or
          out
          (shl (cast (array-ref buffer (+ offset index)) : i64) (* 8 index)))))
    out))

;: Classified NTSTATUS of a registry call.
(defenum NtStatus
  (NtOk)
  (NtMissing)
  (NtDenied)
  (NtSmall)
  (NtNoMore)
  (NtFailed i64))

;: Map the NTSTATUS values the reader distinguishes.
(define (classify [status : i32]) : NtStatus
  (cond
    [(= status (cast 0 : i32)) (NtOk)]
    [(or (= status (cast 0xc0000034 : i32)) (= status (cast 0xc000003a : i32)))
      (NtMissing)]
    [(= status (cast 0xc0000022 : i32)) (NtDenied)]
    [(or (= status (cast 0x80000005 : i32)) (= status (cast 0xc0000023 : i32)))
      (NtSmall)]
    [(= status (cast 0x8000001a : i32)) (NtNoMore)]
    [else (NtFailed (bit-and (cast status : i64) 0xffffffff))]))

;: Append the ASCII bytes of `text` to UTF-16 `out` starting at `at`.
(define (put-ascii!
  [out : (&mut (__tl_dyn-array u16))]
  [at : i64]
  [text : (& str)]) : i64
  (for [index (iterator.range 0 (string.string-length text))]
    (set! (array-ref out (+ at index)) (cast (string.char-at text index) : u16)))
  (+ at (string.string-length text)))

;: The NT name `\Registry\Machine\<path>` or `<current user key>\<path>` as
;: UTF-16, or the failed RtlFormatCurrentUserKeyPath status.
(cfg
  windows
  (define (nt-key-name [hive : windows.Hive] [path : (& str)]) : (Tuple
      i32
      (__tl_dyn-array u16))
    (match hive
      [(windows.Machine)
        (let
          [prefix : String "\\Registry\\Machine\\"]
          [out : (__tl_dyn-array u16)
            (__tl_make-array
              u16
              (+ (string.string-length (& prefix)) (string.string-length path)))]
          (let
            [middle : i64 (put-ascii! (&mut out) 0 (& prefix))]
            (put-ascii! (&mut out) middle path))
          (tuple (cast 0 : i32) out))]
      [(windows.CurrentUser)
        (let
          [user : NtUnicodeString
            (NtUnicodeString (cast 0 : u16) (cast 0 : u16) 0)]
          [status : i32
            (unsafe
              (rtl-format-current-user-key-path (ptr-addr-of user)))]
          (if (!= status (cast 0 : i32))
            (tuple status (__tl_make-array u16 0))
            (let
              [units : i64 (/ (cast user.length : i64) 2)]
              [out : (__tl_dyn-array u16)
                (__tl_make-array u16 (+ units 1 (string.string-length path)))]
              [source : (Ptr u8)
                (unsafe
                  (int->ptr (cast user.buffer : u64) : (Ptr u8)))]
              (for [index (iterator.range 0 units)]
                (set!
                  (array-ref out index)
                  (unsafe
                    (bit-or
                      (cast (ptr-read (ptr-offset source (* 2 index))) : u16)
                      (shl
                        (cast
                          (ptr-read (ptr-offset source (+ (* 2 index) 1)))
                          : u16)
                        8)))))
              (unsafe
                (rtl-free-unicode-string (ptr-addr-of user)))
              (set! (array-ref out units) (cast 92 : u16))
              (put-ascii! (&mut out) (+ units 1) path)
              (tuple (cast 0 : i32) out))))])))

;: Open `path` under `hive` read-only; the handle is valid only for NtOk.
(cfg
  windows
  (define (open-key [hive : windows.Hive] [path : (& str)]) : (Tuple
      NtStatus
      i64)
    (let
      [named (nt-key-name hive path)]
      [name-units : (__tl_dyn-array u16) (tuple-ref named 1)]
      (if (!= (tuple-ref named 0) (cast 0 : i32))
        ;; Hive resolution failure is an error, even for a missing SID.
        (tuple
          (match (classify (tuple-ref named 0))
            [(NtDenied) (NtDenied)]
            [_ (NtFailed (bit-and (cast (tuple-ref named 0) : i64) 0xffffffff))])
          -1)
        (let
          [bytes : u16 (cast (* 2 (array-length name-units)) : u16)]
          [name : NtUnicodeString
            (NtUnicodeString
              bytes
              bytes
              (cast
                (unsafe
                  (ptr->int (ptr-cast (__tl_array-data name-units) : (Ptr u16))))
                : i64))]
          [attributes : NtObjectAttributes
            (NtObjectAttributes
              (cast 48 : u32)
              0
              (cast
                (unsafe
                  (ptr->int (ptr-cast (ptr-addr-of name) : (Ptr u8))))
                : i64)
              object-case-insensitive
              0
              0)]
          [handle : i64 -1]
          [status : i32
            (unsafe
              (nt-open-key-ex
                (ptr-addr-of handle)
                key-read
                (ptr-addr-of attributes)
                (cast 0 : u32)))]
          (tuple (classify status) handle))))))

;: Close a handle from a successful `open-key`, exactly once.
(cfg
  windows
  (define (close-key [handle : i64]) : unit
    (unsafe
      (nt-close handle))
    unit))

;: Enumerate up to `cap` ASCII subkey names of an open key.
(cfg
  windows
  (define (enumerate [handle : i64] [cap : i64]) : windows.KeyList
    (let
      [names : strings.Vec (strings.with-capacity 0)]
      [buffer : (__tl_dyn-array u8) (__tl_make-array u8 enumerate-buffer-bytes)]
      [index : i64 0]
      (while true
        (let
          [written : u32 (cast 0 : u32)]
          [status : i32
            (unsafe
              (nt-enumerate-key
                handle
                (cast index : u32)
                (cast 0 : u32)
                (ptr-cast (__tl_array-data buffer) : (MutPtr u8))
                (cast enumerate-buffer-bytes : u32)
                (ptr-addr-of written)))]
          (match (classify status)
            [(NtNoMore) (return (windows.Keys names))]
            [(NtOk) unit]
            [(NtDenied) (return (windows.KeysDenied))]
            [(NtMissing) (return (windows.KeysFailed 0xc0000034))]
            [(NtSmall) (return (windows.KeysFailed 0x80000005))]
            [(NtFailed code) (return (windows.KeysFailed code))])
          (when (>= index cap) (return (windows.KeysTooMany)))
          (when (< (cast written : i64) 16) (return (windows.KeysMalformed)))
          (let
            [length : i64 (buffer-u32 (& buffer) 12)]
            (when
              (or
                (= length 0)
                (!= (% length 2) 0)
                (> (+ 16 length) (cast written : i64))
                (> (+ 16 length) enumerate-buffer-bytes))
              (return (windows.KeysMalformed)))
            (let
              [text : byte_buf.ByteBuf (byte_buf.with-capacity (/ length 2))]
              (for [unit-index (iterator.range 0 (/ length 2))]
                (let
                  [low : u8 (array-ref buffer (+ 16 (* 2 unit-index)))]
                  [high : u8 (array-ref buffer (+ 17 (* 2 unit-index)))]
                  ;; Store thumbprint names are ASCII; no hash is verified.
                  (when
                    (or
                      (!= high (cast 0 : u8))
                      (= low (cast 0 : u8))
                      (= low (cast 92 : u8))
                      (>= low (cast 128 : u8)))
                    (return (windows.KeysMalformed)))
                  (set! text (byte_buf.push text low))))
              (strings.push-ref! (&mut names) (byte_buf.to-string text)))))
        (+= index 1))
      (windows.Keys names))))

;: Read value `name` of an open key, refusing data over `cap` bytes.
(cfg
  windows
  (define (query [handle : i64] [name : (& str)] [cap : i64]) : windows.ValueRead
    (let
      [units : (__tl_dyn-array u16)
        (__tl_make-array u16 (string.string-length name))]
      [expected-type : i64
        (if (string.eq name "Flags")
          4
          3)]
      [size : i64 value-buffer-bytes]
      (put-ascii! (&mut units) 0 name)
      (let
        [bytes : u16 (cast (* 2 (array-length units)) : u16)]
        [value-name : NtUnicodeString
          (NtUnicodeString
            bytes
            bytes
            (cast
              (unsafe
                (ptr->int (ptr-cast (__tl_array-data units) : (Ptr u16))))
              : i64))]
        (for [attempt (iterator.range 0 2)]
          (let
            [buffer : (__tl_dyn-array u8) (__tl_make-array u8 size)]
            [written : u32 (cast 0 : u32)]
            [status : i32
              (unsafe
                (nt-query-value-key
                  handle
                  (ptr-addr-of value-name)
                  (cast 2 : u32)
                  (ptr-cast (__tl_array-data buffer) : (MutPtr u8))
                  (cast size : u32)
                  (ptr-addr-of written)))]
            (match (classify status)
              [(NtOk)
                (when
                  (or
                    (< (cast written : i64) 12)
                    (!= (buffer-u32 (& buffer) 4) expected-type))
                  (return (windows.ValueMalformed)))
                (let
                  [length : i64 (buffer-u32 (& buffer) 8)]
                  (when (> length cap) (return (windows.ValueTooLarge)))
                  (when
                    (or
                      (> (+ 12 length) size)
                      (> (+ 12 length) (cast written : i64)))
                    (return (windows.ValueMalformed)))
                  (let
                    [out : byte_buf.ByteBuf (byte_buf.with-capacity length)]
                    (for [index (iterator.range 0 length)]
                      (set!
                        out
                        (byte_buf.push out (array-ref buffer (+ 12 index)))))
                    (return (windows.Value out))))]
              [(NtSmall)
                (let
                  [needed : i64 (cast written : i64)]
                  (when (> (- needed 12) cap) (return (windows.ValueTooLarge)))
                  (when
                    (or (= attempt 1) (<= needed size))
                    (return (windows.ValueFailed 0x80000005)))
                  (set! size needed))]
              [(NtMissing) (return (windows.ValueMissing))]
              [(NtDenied) (return (windows.ValueDenied))]
              [(NtNoMore) (return (windows.ValueFailed 0x8000001a))]
              [(NtFailed code) (return (windows.ValueFailed code))])))
        (windows.ValueFailed 0x80000005)))))

;: `Registry.subkeys` over the live registry.
(cfg
  windows
  (define (host-subkeys [hive : windows.Hive] [path : String] [cap : i64]) : windows.KeyList
    (let
      [opened (open-key hive (& path))]
      (match (tuple-ref opened 0)
        [(NtOk)
          (let
            [result : windows.KeyList (enumerate (tuple-ref opened 1) cap)]
            (close-key (tuple-ref opened 1))
            result)]
        [(NtMissing) (windows.KeysMissing)]
        [(NtDenied) (windows.KeysDenied)]
        [(NtFailed code) (windows.KeysFailed code)]
        [_ (windows.KeysFailed 0)]))))

;: `Registry.value` over the live registry.
(cfg
  windows
  (define (host-value
    [hive : windows.Hive]
    [path : String]
    [name : String]
    [cap : i64]) : windows.ValueRead
    (let
      [opened (open-key hive (& path))]
      (match (tuple-ref opened 0)
        [(NtOk)
          (let
            [result : windows.ValueRead
              (query (tuple-ref opened 1) (& name) cap)]
            (close-key (tuple-ref opened 1))
            result)]
        [(NtMissing) (windows.ValueMissing)]
        [(NtDenied) (windows.ValueDenied)]
        [(NtFailed code) (windows.ValueFailed code)]
        [_ (windows.ValueFailed 0)]))))

;: The live registry through the audited ntdll imports.
(cfg
  windows
  (define (host-registry) : windows.Registry
    (windows.Registry host-subkeys host-value)))