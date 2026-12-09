(cfg windows (import stdlib.byte_buf))
(cfg windows (import stdlib.fs))
(cfg windows (import stdlib.io))
(cfg windows (import stdlib.str_cat))
(cfg windows (import stdlib.string))
(cfg windows (import stdlib.test))

(cfg
  windows
  (unsafe
    (extern (create-symbolic-link
      [link : (Ptr u8)]
      [target : (Ptr u8)]
      [flags : u32]) : u8 (:symbol "CreateSymbolicLinkA"))))

(cfg windows (extern (get-acp) : u32 (:symbol "GetACP")))

(cfg
  windows
  (unsafe
    (extern (set-file-attributes [path : (Ptr u8)] [attributes : u32]) : i32 (:symbol "SetFileAttributesA"))))

(cfg
  windows
  (define (write-text [path : (& str)] [text : (& str)]) : unit
    (test.assert-i64-eq
      (io.write-file-status path (byte_buf.str-as-bytes text))
      0
      "write fixture file")))

(cfg
  windows
  (define (check-text [path : (& str)] [expected : (& str)]) : unit
    (match (io.try-read-file path)
      [(OkIoBytes bytes)
        (test.assert-string-eq
          (byte_buf.to-string bytes)
          expected
          "named file bytes")]
      [(ErrIoBytes error) (io.panic (io.error-message error))])))

(cfg
  windows
  (define (replace-status [source : (& str)] [destination : (& str)]) : i64
    (match (fs.try-atomic-replace source destination)
      [(OkIoUnit) 0]
      [(ErrIoUnit (IoPermissionDenied _)) 5]
      [(ErrIoUnit (IoNotFound _)) 2]
      [(ErrIoUnit (IoInvalidPath _)) 87]
      [(ErrIoUnit (IoSystemCode code _)) code]
      [(ErrIoUnit error) (io.panic (io.error-message error))])))

(cfg
  windows
  (define (wide-path [path : (& str)]) : (__tl_dyn-array u16)
    (let
      [bytes : (__tl_dyn-array u8) (io.c-string path)]
      [wide : (__tl_dyn-array u16)
        (unsafe
          (io.windows-extended-path (io.array-const-ptr bytes)))]
      (test.assert-true
        (> (array-length wide) 0)
        "extended-length fixture path")
      wide)))

(cfg
  windows
  (define (legacy-status [source : (& str)] [destination : (& str)]) : i64
    (let
      [from : (__tl_dyn-array u16) (wide-path source)]
      [to : (__tl_dyn-array u16) (wide-path destination)]
      (unsafe
        (if (=
          (fs.fs-win-move-file-ex
            (ptr-cast (__tl_array-data from) : (Ptr u16))
            (ptr-cast (__tl_array-data to) : (Ptr u16))
            9)
          0)
          (cast (fs.fs-win-get-last-error) : i64)
          0)))))

(cfg
  windows
  (define (set-attributes [path : (& str)] [attributes : u32]) : unit
    (let
      [bytes : (__tl_dyn-array u8) (io.c-string path)]
      [result : i32
        (unsafe
          (set-file-attributes (io.array-const-ptr bytes) attributes))]
      (test.assert-i64-eq (cast result : i64) 1 "set fixture file attributes"))))

(cfg
  windows
  (define (open-reader [path : (& str)] [sharing : i64]) : i64
    (let
      [bytes : (__tl_dyn-array u8) (io.c-string path)]
      (unsafe
        (io.windows-create-file
          (io.array-const-ptr bytes)
          0x80000000
          sharing
          0
          3
          0x80
          0)))))

(cfg
  windows
  (define (check-old-native-reader [reader : i64]) : unit
    (let
      [bytes : (Array u8 4) (make-array u8 4)]
      [count : i32 0]
      [result : i32
        (unsafe
          (io.io-win-read-file
            reader
            (ptr-addr-of (array-ref bytes 0))
            4
            (ptr-addr-of count)
            0))]
      [closed : i32
        (unsafe
          (fs.fs-win-close-handle reader))]
      (test.assert-i64-eq (cast closed : i64) 1 "close native reader")
      (test.assert-i64-eq
        (cast result : i64)
        1
        "read from original native handle")
      (test.assert-i64-eq
        (cast count : i64)
        3
        "original native handle byte count")
      (test.assert-string-eq
        (unsafe
          (string-from-bytes (ptr-addr-of (array-ref bytes 0)) 3))
        "old"
        "original native handle bytes"))))

(cfg
  windows
  (define (check-public-reader-replacement
    [source : (& str)]
    [destination : (& str)]) : unit
    (match (io.file-open destination (OpenRead))
      [(ErrIoFile error) (io.panic (io.error-message error))]
      [(OkIoFile reader)
        (let
          [status : i64 (replace-status source destination)]
          [result : io.ResultIoRead (io.file-read-chunk (& reader) 32)]
          (when
            (= status 0)
            (check-text destination "new payload")
            (test.assert-true
              (not (io.file-exists? (string.copy source)))
              "stage disappeared while old handle is live"))
          (let
            [closed : io.ResultIoUnit (io.file-close reader)]
            (test.assert-i64-eq
              status
              0
              "public replacement with a live public reader")
            (test.assert-true (io.result-unit-ok? closed) "close public reader")
            (match result
              [(OkIoRead read)
                (test.assert-string-eq
                  (byte_buf.to-string (io.file-read-bytes read))
                  "old"
                  "original public handle bytes")]
              [(ErrIoRead error) (io.panic (io.error-message error))])))])))

;; Run the measured legacy and production controls with the same setup.
(cfg
  windows
  (define (check-control
    [source : (& str)]
    [destination : (& str)]
    [legacy : bool]
    [sharing : i64]
    [readonly : bool]
    [expected : i64]) : unit
    (write-text source "new payload")
    (write-text destination "old")
    (when readonly (set-attributes destination (cast 1 : u32)))
    (if (and (not legacy) (= sharing 7))
      (check-public-reader-replacement source destination)
      (let
        [reader : i64
          (if (= sharing 0)
            0
            (open-reader destination sharing))]
        (test.assert-true (not (= reader -1)) "open native reader")
        (let
          [status : i64
            (if legacy
              (legacy-status source destination)
              (replace-status source destination))]
          (when (not (= sharing 0)) (check-old-native-reader reader))
          (test.assert-i64-eq
            status
            expected
            "replace status under fixture sharing mode"))))
    (when readonly (set-attributes destination (cast 0x80 : u32)))
    (when
      (not (= expected 0))
      (check-text destination "old")
      (check-text source "new payload")
      (test.assert-i64-eq
        (replace-status source destination)
        0
        "replace after clearing obstruction"))
    (check-text destination "new payload")
    (test.assert-true
      (not (io.file-exists? (string.copy source)))
      "stage disappeared")
    (test.assert-i64-eq
      (fs.remove-file-status destination)
      0
      "remove fixture destination")))

(cfg
  windows
  (define (repeat-a [count : i64]) : String
    (let
      [bytes : (__tl_dyn-array u8) (__tl_make-array u8 count)]
      [index : i64 0]
      (while (< index count)
        (set! (array-ref bytes index) (cast 97 : u8))
        (+= index 1))
      (unsafe
        (string-from-bytes (io.array-const-ptr bytes) count)))))

(cfg
  windows
  (define (check-invalid-paths [source : (& str)] [destination : (& str)]) : unit
    ;; An extended-length path keeps its text, so its size is exact: 32767
    ;; units including the NUL fit and one more unit is rejected with 206.
    (let
      [limit : String (str_cat.str-cat "\\\\?\\" (repeat-a 32762))]
      [path : (__tl_dyn-array u8) (io.c-string (& limit))]
      [wide : (__tl_dyn-array u16)
        (unsafe
          (io.windows-extended-path (io.array-const-ptr path)))]
      (test.assert-i64-eq
        (array-length wide)
        32767
        "conversion size includes the terminal NUL")
      (test.assert-i64-eq
        (cast (array-ref wide 32766) : i64)
        0
        "extended path terminator"))
    (let
      [over : String (str_cat.str-cat "\\\\?\\" (repeat-a 32763))]
      [path : (__tl_dyn-array u8) (io.c-string (& over))]
      [wide : (__tl_dyn-array u16)
        (unsafe
          (io.windows-extended-path (io.array-const-ptr path)))]
      (test.assert-i64-eq (array-length wide) 0 "extended path overflow")
      (test.assert-i64-eq
        (cast (fs.fs-win-get-last-error) : i64)
        206
        "extended path overflow error"))
    (test.assert-i64-eq (replace-status source destination) 2 "missing source")
    (write-text source "stage")
    (let
      [prefix : byte_buf.ByteBuf
        (byte_buf.from-bytes (byte_buf.str-as-bytes destination))]
      [with-nul : byte_buf.ByteBuf (byte_buf.push prefix (cast 0 : u8))]
      [nul-path : String
        (byte_buf.to-string (byte_buf.append-string with-nul "suffix"))]
      (test.assert-i64-eq
        (replace-status source (& nul-path))
        87
        "embedded NUL destination")
      (test.assert-i64-eq
        (replace-status (& nul-path) destination)
        87
        "embedded NUL source"))
    (test.assert-i64-eq
      (replace-status source (repeat-a 32767))
      87
      "wide path overflow")
    (test.assert-i64-eq
      (replace-status source (repeat-a 131068))
      87
      "narrow path overflow")
    (when
      (and
        (= (fs.fs-win-are-file-apis-ansi) 1)
        (= (get-acp) (cast 65001 : u32)))
      (let
        [invalid : u8 (cast 0xff : u8)]
        [malformed : String
          (unsafe
            (string-from-bytes (ptr-addr-of invalid) 1))]
        (test.assert-i64-eq
          (replace-status source (& malformed))
          1113
          "malformed UTF-8")))
    (check-text source "stage")
    (test.assert-true
      (not (io.file-exists? (string.copy destination)))
      "invalid paths leave destination absent")
    (test.assert-i64-eq
      (replace-status source destination)
      0
      "replace at absent destination")
    (check-text destination "stage")
    (test.assert-i64-eq
      (fs.remove-file-status destination)
      0
      "remove fixture destination")))

(cfg
  windows
  (define (check-rename-completion [source : (& str)] [destination : (& str)]) : unit
    (test.assert-i64-eq
      (comptime (size-of (type fs.FsWindowsRenameInfo)))
      24
      "rename info size")
    (test.assert-i64-eq
      (comptime (offset-of (type fs.FsWindowsRenameInfo) flags))
      0
      "flags offset")
    (test.assert-i64-eq
      (comptime (offset-of (type fs.FsWindowsRenameInfo) root-directory))
      8
      "root offset")
    (test.assert-i64-eq
      (comptime (offset-of (type fs.FsWindowsRenameInfo) name-bytes))
      16
      "length offset")
    (test.assert-i64-eq
      (comptime (offset-of (type fs.FsWindowsRenameInfo) first-unit))
      20
      "name offset")
    (write-text source "stage")
    (write-text destination "old")
    (let
      [from : (__tl_dyn-array u16) (wide-path source)]
      [to : (__tl_dyn-array u16) (wide-path destination)]
      (unsafe
        (let
          [from-path : (Ptr u16) (ptr-cast (__tl_array-data from) : (Ptr u16))]
          [to-path : (Ptr u16) (ptr-cast (__tl_array-data to) : (Ptr u16))]
          (test.assert-i64-eq
            (fs.fs-windows-finish-atomic-replace 87 6 from-path to-path)
            22
            "preserve primary failure when cleanup fails")
          (test.assert-i64-eq
            (fs.fs-windows-finish-atomic-replace 5 6 from-path to-path)
            13
            "preserve permission denial when cleanup fails")
          (test.assert-i64-eq
            (fs.fs-windows-finish-atomic-replace 50 0 from-path to-path)
            50
            "preserve error 50")
          (test.assert-i64-eq
            (fs.fs-windows-finish-atomic-replace 33 0 from-path to-path)
            33
            "preserve lock violation")
          (test.assert-i64-eq
            (fs.fs-windows-finish-atomic-replace 0 32 from-path to-path)
            -32
            "report cleanup failure after commit")
          (check-text source "stage")
          (check-text destination "old")
          (test.assert-i64-eq
            (fs.fs-windows-finish-atomic-replace 87 0 from-path to-path)
            0
            "publish with the compatibility operation")
          (test.assert-i64-eq
            (fs.fs-windows-finish-atomic-replace 87 0 from-path to-path)
            io.io-status-not-found
            "propagate the compatibility operation's missing-source status"))))
    (test.assert-true
      (not (io.file-exists? (string.copy source)))
      "compatibility operation removes the stage name")
    (check-text destination "stage")
    (test.assert-i64-eq
      (fs.remove-file-status destination)
      0
      "remove compatibility operation destination")))

(cfg
  windows
  (define (check-path-forms [source : (& str)] [destination : (& str)]) : unit
    (let
      [cwd : String (fs.current-dir)]
      [absolute : String (fs.path-join (& cwd) destination)]
      (check-control source (& absolute) false 7 false 0)
      ;; Drive-relative paths use the current directory on the named drive.
      ;; Rooted paths begin at the root of the current drive.
      (when
        (= (string.char-at (& cwd) 1) ':')
        (let
          [drive : String (string.substring (& cwd) 0 2)]
          [drive-relative : String
            (str_cat.str-cat drive (string.copy destination))]
          [rooted : String
            (string.substring
              (& absolute)
              2
              (- (string.string-length (& absolute)) 2))]
          (check-control source (& drive-relative) false 7 false 0)
          (check-control source (& rooted) false 7 false 0))))))

(cfg
  windows
  (define (check-source-link
    [root : (& str)]
    [source : (& str)]
    [destination : (& str)]) : unit
    (let
      [original : String (fs.path-join root "original")]
      [target : (__tl_dyn-array u8) (io.c-string "original")]
      [link : (__tl_dyn-array u8) (io.c-string source)]
      (write-text (& original) "original bytes")
      (write-text destination "old")
      (unsafe
        (when
          (=
            (create-symbolic-link
              (io.array-const-ptr link)
              (io.array-const-ptr target)
              (cast 2 : u32))
            0)
          (test.assert-i64-eq
            (cast (fs.fs-win-get-last-error) : i64)
            0
            "CreateSymbolicLinkA Win32 error")))
      (check-text source "original bytes")
      (test.assert-i64-eq
        (replace-status source destination)
        0
        "replace with source link")
      (check-text (& original) "original bytes")
      (test.assert-true
        (not (io.file-exists? (string.copy source)))
        "source link moved")
      (test.assert-i64-eq
        (fs.remove-file-status (& original))
        0
        "unlink original target")
      (write-text (& original) "changed target")
      (check-text destination "changed target")
      (test.assert-i64-eq
        (fs.remove-file-status destination)
        0
        "remove moved link")
      (check-text (& original) "changed target")
      (test.assert-i64-eq
        (fs.remove-file-status (& original))
        0
        "remove original"))))

(cfg
  windows
  (define (check-utf8-surrogate-pair) : unit
    (let
      [utf8 : (__tl_dyn-array u8) (io.c-string "😀")]
      [wide : (Array u16 3) (make-array u16 3)]
      (unsafe
        (let
          [path : (Ptr u8) (io.array-const-ptr utf8)]
          [units : i64
            (cast
              (fs.fs-win-multi-byte-to-wide-char
                (cast 65001 : u32)
                (cast 8 : u32)
                path
                -1
                (int->ptr (cast 0 : u64) : (MutPtr u16))
                0)
              : i64)]
          (test.assert-i64-eq units 3 "surrogate pair plus terminator")
          (test.assert-i64-eq
            (cast
              (fs.fs-win-multi-byte-to-wide-char
                (cast 65001 : u32)
                (cast 8 : u32)
                path
                -1
                (ptr-addr-of (array-ref wide 0))
                (cast units : i32))
              : i64)
            3
            "UTF-8 conversion")))
      (test.assert-i64-eq
        (cast (array-ref wide 0) : i64)
        0xd83d
        "high surrogate")
      (test.assert-i64-eq
        (cast (array-ref wide 1) : i64)
        0xde00
        "low surrogate")
      (test.assert-i64-eq (cast (array-ref wide 2) : i64) 0 "wide terminator"))))

;; Use bytes that actually decode in the process file API codepage.
;; A pair can encode one character on DBCS hosts or two on SBCS hosts.
(cfg
  windows
  (define (check-native-name [root : (& str)] [source : (& str)]) : unit
    (let
      [page : u32
        (cast
          (if (= (fs.fs-win-are-file-apis-ansi) 0)
            1
            0)
          : u32)]
      [bytes : (Array u8 2) (make-array u8 2)]
      [wide : (Array u16 2) (make-array u16 2)]
      [lead : i64 0xa1]
      (set! (array-ref bytes 1) (cast 0xa9 : u8))
      (while (<= lead 0xfe)
        (set! (array-ref bytes 0) (cast lead : u8))
        (unsafe
          (let
            [data : (Ptr u8)
              (ptr-cast (ptr-addr-of (array-ref bytes 0)) : (Ptr u8))]
            [count : i32
              (fs.fs-win-multi-byte-to-wide-char
                page
                (cast 8 : u32)
                data
                2
                (ptr-addr-of (array-ref wide 0))
                2)]
            (when
              (and (> count 0) (>= (array-ref wide 0) (cast 0xa0 : u16)))
              (let
                [name : String (string-from-bytes data 2)]
                [destination : String (fs.path-join root (& name))]
                (check-control source (& destination) false 7 false 0)
                (return unit)))))
        (+= lead 1))
      (io.panic "no representable non-ASCII filename"))))

;; The CLI suite releases this noncooperating reader after the package
;; transaction finishes, making retry exhaustion independent of scheduling.
(cfg
  windows
  (define (hold-reader) : i64
    (let
      [destination : String (io.arg 2)]
      [ready : String (io.arg 3)]
      [release : String (io.arg 4)]
      [reader : i64 (open-reader (& destination) 3)]
      [polls : i64 0]
      (test.assert-true
        (not (= reader -1))
        "open package lock without delete sharing")
      (write-text (& ready) "ready")
      (while (and
        (< polls 6000)
        (not (io.file-exists? (string.copy (& release)))))
        (fs.fs-win-sleep (cast 10 : u32))
        (+= polls 1))
      (let
        [closed : i32
          (unsafe
            (fs.fs-win-close-handle reader))]
        (test.assert-i64-eq (cast closed : i64) 1 "close held lock reader")
        (test.assert-true (< polls 6000) "reader received release signal"))
      0)))

(cfg
  windows
  (define (main) : i64
    (when
      (and (= (io.arg-count) 5) (string.eq (io.arg 1) "--hold-reader"))
      (return (hold-reader)))
    (let
      [root : String
        (match (fs.try-create-temp-dir-in "." "rename-ex")
          [(OkIoString path) path]
          [(ErrIoString error) (io.panic (io.error-message error))])]
      [source : String (fs.path-join (& root) "stage")]
      [destination : String (fs.path-join (& root) "published")]
      (check-rename-completion (& source) (& destination))
      (check-control (& source) (& destination) true 0 false 0)
      (check-control (& source) (& destination) true 3 false 5)
      (check-control (& source) (& destination) true 7 false 5)
      (check-control (& source) (& destination) true 0 true 5)
      (check-control (& source) (& destination) false 0 false 0)
      (check-control (& source) (& destination) false 3 false 32)
      (check-control (& source) (& destination) false 7 false 0)
      (check-control (& source) (& destination) false 0 true 5)
      (check-invalid-paths (& source) (& destination))
      (check-path-forms (& source) (& destination))
      (check-source-link (& root) (& source) (& destination))
      (check-utf8-surrogate-pair)
      (check-native-name (& root) (& source))
      (when
        (and
          (= (fs.fs-win-are-file-apis-ansi) 1)
          (= (get-acp) (cast 65001 : u32)))
        (let
          [unicode : String (fs.path-join (& root) "é-日本-😀")]
          (check-control (& source) (& unicode) false 7 false 0)))
      (test.assert-i64-eq
        (fs.remove-dir-status (& root))
        0
        "remove fixture directory")
      42)))