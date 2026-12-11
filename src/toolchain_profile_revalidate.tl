;# Revalidate the files a sealed native-toolchain profile or link plan names
;# (#7508). A row names a logical root id and a normalized relative path;
;# machine-local `ToolchainRootBindings` map each id to an absolute root that
;# never enters canonical profile bytes. Every use opens the bound root, walks
;# the path one component at a time through retained directory capabilities
;# (no symlink, junction, mount or `..` escape and no whole-path fallback),
;# snapshots the acquired regular file, streams it through one reusable buffer
;# into SHA-256 to a confirmed end of file, and compares shape, size and
;# digest. The file must keep its identity and length through the read, and on
;# Linux its name must still resolve to it afterward. The result is a typed
;# inventory, or the first failing row named by logical root and relative
;# path: local roots never appear in a diagnostic.
;#
;# Limits: the files are closed on return and a spawned tool reopens their
;# paths, so this is a check immediately before use, not sealing through use;
;# and equal sizes and snapshots show the file was not replaced or resized
;# while it was read, not that its bytes cannot change afterward.
(import native_link_manifest_core as core)
(import native_link_manifest_types as n)
(import stdlib.byte_buf)
(import stdlib.clone)
(import stdlib.crypto_sha256 as sha)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.str_cat)
(cfg (not windows) (import stdlib.fs_rooted_linux as lx))
(cfg windows (import stdlib.fs_rooted_windows as wx))

(define bindings-version : u32
  (cast 1 : u32))
(define max-rows : i64
  4096)
(define max-path-bytes : i64
  4096)
(define max-components : i64
  64)
(define max-file-bytes : i64
  4294967296)
(define max-total-bytes : i64
  17179869184)
(define buffer-bytes : i64
  65536)
(define head-bytes : i64
  20)

;: Machine-local operational bindings from logical root id to absolute root.
(defstruct ToolchainRootBindings
  (version u32)
  (roots (__tl_dyn-array n.NativeRootBinding)))

;: The file kind a row requires, checked from its leading bytes. A
;: `DirectoryNode` row names a real directory (a default library search
;: root): every component, the leaf included, is reopened as a directory and
;: nothing is read; an empty relative path names the bound root itself.
(defenum FileShape
  (ElfFile)
  (ArchiveFile)
  (AnyFile)
  (DirectoryNode))

(define (directory? [shape : (& FileShape)]) : bool
  (match shape
    [(DirectoryNode) true]
    [_ false]))

;: One declared file. `size` is -1 when the row declares none.
(defstruct ToolchainFileSeal
  (root-id String)
  (relative String)
  (shape FileShape)
  (size i64)
  (content n.ExpectedContent))

;: What one use observed. `sha256` is meaningful only when `hashed`.
(defstruct ToolchainFileObservation
  (size i64)
  (hashed bool)
  (sha256 (Array u8 32))
  (head (Array u8 20))
  (head-length i64))

;: `EscapesRoot` is a symlinked leaf or a mount crossing; `UnexpectedNode` a
;: FIFO, device or directory where a file is declared, or a path component
;: that is not a real directory, a symlinked one included.
(defenum RevalidateReason
  (UnsupportedBindings)
  (InvalidBinding)
  (DuplicateBinding)
  (MissingBinding)
  (InvalidPath)
  (LimitExceeded)
  (RootUnavailable)
  (MissingFile)
  (EscapesRoot)
  (UnexpectedNode)
  (WrongShape)
  (WrongSize)
  (WrongDigest)
  (ChangedDuringUse)
  (ReadFailed))

;: `row` is -1 for a binding failure, which names the binding's id.
(defstruct RevalidateRejection
  (row i64)
  (root-id String)
  (relative String)
  (reason RevalidateReason))

(defenum ToolchainInventory
  (InventoryAdmitted (__tl_dyn-array ToolchainFileObservation))
  (InventoryRejected RevalidateRejection))

(defenum Acquired
  (AcquiredFile ToolchainFileObservation)
  (AcquireFailed RevalidateReason))

(define (reason-name [reason : (& RevalidateReason)]) : String
  (match reason
    [(UnsupportedBindings) "unsupported-bindings-version"]
    [(InvalidBinding) "invalid-binding"]
    [(DuplicateBinding) "duplicate-binding"]
    [(MissingBinding) "missing-binding"]
    [(InvalidPath) "invalid-path"]
    [(LimitExceeded) "limit-exceeded"]
    [(RootUnavailable) "root-unavailable"]
    [(MissingFile) "missing-file"]
    [(EscapesRoot) "escapes-root"]
    [(UnexpectedNode) "unexpected-node"]
    [(WrongShape) "wrong-kind"]
    [(WrongSize) "wrong-size"]
    [(WrongDigest) "wrong-digest"]
    [(ChangedDuringUse) "changed-during-use"]
    [(ReadFailed) "read-failed"]))

;: `row N root/relative: reason`, without the local root.
(define (rejection-text [rejection : (& RevalidateRejection)]) : String
  (str_cat.str-cat
    "row "
    (string.int->string rejection.row)
    " "
    (string.copy (& rejection.root-id))
    "/"
    (string.copy (& rejection.relative))
    ": "
    (reason-name (& rejection.reason))))

(define (reject
  [row : i64]
  [root-id : (& str)]
  [relative : (& str)]
  [reason : RevalidateReason]) : ToolchainInventory
  (InventoryRejected
    (RevalidateRejection
      row
      (string.copy root-id)
      (string.copy relative)
      reason)))

(define (absolute-root? [path : (& str)]) : bool
  (and
    (core.name? path)
    (cfg
      windows
      (or
        (string.is-string-prefix-at path "\\\\" 0)
        (and
          (>= (string.string-length path) 3)
          (= (string.string-ref path 1) ':')
          (or
            (= (string.string-ref path 2) '\\')
            (= (string.string-ref path 2) '/'))))
      (string.is-string-prefix-at path "/" 0))))

(define (copy-roots [roots : (& roots (__tl_dyn-array n.NativeRootBinding))]) : (__tl_dyn-array
    n.NativeRootBinding)
  (let
    [out : (__tl_dyn-array n.NativeRootBinding)
      (__tl_make-array n.NativeRootBinding (array-length roots))]
    (for [i (iterator.range 0 (array-length roots))]
      (set!
        (array-ref out i)
        (n.NativeRootBinding
          (string.copy (& (array-ref (deref roots) i).root-id))
          (string.copy (& (array-ref (deref roots) i).host-path)))))
    out))

(define (bound-root [bindings : (& b ToolchainRootBindings)] [id : (& str)]) : i64
  (for [i (iterator.range 0 (array-length (& bindings.roots)))]
    (when (string.eq id (& (array-ref bindings.roots i).root-id)) (return i)))
  -1)

(define (component-count [relative : (& str)]) : i64
  (let
    [count : i64 1]
    (for [i (iterator.range 0 (string.string-length relative))]
      (when (= (string.string-ref relative i) '/') (+= count 1)))
    count))

;: Check every binding and row before any filesystem access.
(define (validate
  [bindings : (& b ToolchainRootBindings)]
  [seals : (& s (__tl_dyn-array ToolchainFileSeal))]) : ToolchainInventory
  (when
    (!= bindings.version bindings-version)
    (return (reject -1 "" "" (UnsupportedBindings))))
  (when
    (or
      (> (array-length (& bindings.roots)) max-rows)
      (> (array-length seals) max-rows))
    (return (reject -1 "" "" (LimitExceeded))))
  (for [i (iterator.range 0 (array-length (& bindings.roots)))]
    (let
      [root : (& b n.NativeRootBinding) (& (array-ref bindings.roots i))]
      (when
        (or
          (not (core.id? (& root.root-id)))
          (not (absolute-root? (& root.host-path))))
        (return (reject -1 (& root.root-id) "" (InvalidBinding))))
      (when
        (< (bound-root bindings (& root.root-id)) i)
        (return (reject -1 (& root.root-id) "" (DuplicateBinding))))))
  (for [i (iterator.range 0 (array-length seals))]
    (let
      [seal : (& s ToolchainFileSeal) (& (array-ref (deref seals) i))]
      (cond
        [(< (bound-root bindings (& seal.root-id)) 0)
          (return
            (reject i (& seal.root-id) (& seal.relative) (MissingBinding)))]
        [(not
            (or
              (core.relative? (& seal.relative))
              (and
                (directory? (& seal.shape))
                (= (string.string-length (& seal.relative)) 0))))
          (return (reject i (& seal.root-id) (& seal.relative) (InvalidPath)))]
        [(or
            (> (string.string-length (& seal.relative)) max-path-bytes)
            (> (component-count (& seal.relative)) max-components)
            (> seal.size max-file-bytes))
          (return (reject i (& seal.root-id) (& seal.relative) (LimitExceeded)))]
        [else unit])))
  (InventoryAdmitted (__tl_make-array ToolchainFileObservation 0)))

(define (empty-observation) : ToolchainFileObservation
  (ToolchainFileObservation 0 false (make-array u8 32) (make-array u8 20) 0))

;; A file larger than its row may read is never read: its size alone fails.
(define (oversize [length : i64]) : ToolchainFileObservation
  (let
    [observed : ToolchainFileObservation (empty-observation)]
    (set! observed.size length)
    observed))

;: Fold the first `count` bytes of `buffer` into the observation; the head
;: keeps the leading bytes.
(define (absorb!
  [observed : (&mut o ToolchainFileObservation)]
  [state : (&mut st sha.Sha256State)]
  [buffer : (&mut b bytes)]
  [count : i64]) : bool
  (let
    [data : (&mut b bytes) (byte_buf.bytes-mut-slice-view buffer 0 count)]
    (for [i
      (iterator.range
        0
        (if (< count (- head-bytes observed.head-length))
          count
          (- head-bytes observed.head-length)))]
      (set!
        (array-ref observed.head observed.head-length)
        (byte_buf.bytes-mut-ref data i))
      (+= observed.head-length 1))
    (+= observed.size count)
    (or
      (not observed.hashed)
      (match (sha.update! state data)
        [(sha.Sha256UpdateOk) true]
        [_ false]))))

(define (finish-hash!
  [observed : (&mut o ToolchainFileObservation)]
  [state : (&mut st sha.Sha256State)]) : bool
  (or
    (not observed.hashed)
    (match (sha.finalize! state)
      [(sha.Sha256FinalizeOk value)
        (set! observed.sha256 (sha.digest-bytes (& value)))
        true]
      [_ false])))

;: Bytes to request next: the whole buffer while hashing, else the head.
(define (request [observed : (& o ToolchainFileObservation)]) : i64
  (if observed.hashed
    buffer-bytes
    (- head-bytes observed.head-length)))

;: Stop a hash past `limit`; a head-only read stops once the head is full.
(define (stream-done? [observed : (& o ToolchainFileObservation)] [limit : i64]) : bool
  (if observed.hashed
    (> observed.size limit)
    (>= observed.head-length head-bytes)))

(cfg
  (not windows)
  (define (linux-reason [result : lx.FsLinuxRootedResult]) : RevalidateReason
    (match result
      [(lx.LinuxRootedNotFound) (MissingFile)]
      [(or (lx.LinuxRootedUnsafeResolution) (lx.LinuxRootedCrossDevice))
        (EscapesRoot)]
      [(or (lx.LinuxRootedWrongKind) (lx.LinuxRootedUnsupported))
        (UnexpectedNode)]
      [(lx.LinuxRootedInvalidComponent) (InvalidPath)]
      [(or (lx.LinuxRootedIdentityChanged) (lx.LinuxRootedSourceChanged)
           (lx.LinuxRootedLengthMismatch))
        (ChangedDuringUse)]
      [_ (ReadFailed)])))

(cfg
  (not windows)
  (define (stream-linux!
    [file : (&mut f lx.FsLinuxRootedReadFile)]
    [buffer : (&mut bytes)]
    [hash? : bool]
    [limit : i64]) : Acquired
    (let
      [observed : ToolchainFileObservation (empty-observation)]
      [state : sha.Sha256State (sha.new)]
      (set! observed.hashed hash?)
      (while (not (stream-done? (& observed) limit))
        (let
          [read : lx.FsLinuxRootedReadIntoResult
            (lx.linux-rooted-read-file-into!
              file
              buffer
              (request (& observed))
              lx.linux-rooted-never-cancelled)]
          [operation : lx.FsLinuxRootedResult
            (lx.linux-rooted-read-into-operation (& read))]
          (cond
            [(not (lx.linux-rooted-result-ok? operation))
              (return (AcquireFailed (linux-reason operation)))]
            [(lx.linux-rooted-read-into-eof? (& read)) (break)]
            [(not
                (absorb!
                  (&mut observed)
                  (&mut state)
                  buffer
                  (lx.linux-rooted-read-into-count (& read))))
              (return (AcquireFailed (ReadFailed)))]
            [else unit])))
      (if (finish-hash! (&mut observed) (&mut state))
        (AcquiredFile observed)
        (AcquireFailed (ReadFailed))))))

;; Acquire the leaf beneath `dir`, read it, and check that the same file kept
;; its snapshot through the read and still holds its name afterward.
(cfg
  (not windows)
  (define (read-leaf-linux
    [dir : (& d lx.FsLinuxRootedDirectory)]
    [name : (& str)]
    [buffer : (&mut bytes)]
    [hash? : bool]
    [limit : i64]) : Acquired
    (with
      ([file
          (lx.linux-rooted-reopen-file dir name lx.linux-rooted-never-cancelled)
          lx.cleanup-linux-rooted-read-file])
      (let
        [opened : lx.FsLinuxRootedResult
          (lx.linux-rooted-read-file-result (& file))]
        (unless
          (lx.linux-rooted-result-ok? opened)
          (return (AcquireFailed (linux-reason opened))))
        (let
          [before : lx.FsLinuxRootedSourceSnapshot
            (lx.linux-rooted-read-file-source-snapshot
              (& file)
              lx.linux-rooted-never-cancelled)]
          [length : i64 (lx.linux-rooted-source-length (& before))]
          (unless
            (lx.linux-rooted-result-ok?
              (lx.linux-rooted-source-result (& before)))
            (return
              (AcquireFailed
                (linux-reason (lx.linux-rooted-source-result (& before))))))
          (when (> length limit) (return (AcquiredFile (oversize length))))
          (match (stream-linux! (&mut file) buffer hash? limit)
            [(AcquireFailed why) (AcquireFailed why)]
            [(AcquiredFile observed)
              (let
                [after : lx.FsLinuxRootedSourceSnapshot
                  (lx.linux-rooted-read-file-source-snapshot
                    (& file)
                    lx.linux-rooted-never-cancelled)]
                [named : lx.FsLinuxRootedFinishResult
                  (lx.linux-rooted-source-revalidate
                    dir
                    name
                    (& before)
                    lx.linux-rooted-never-cancelled)]
                (cond
                  [(or
                      (not
                        (lx.linux-rooted-result-ok?
                          (lx.linux-rooted-source-compare (& before) (& after))))
                      (not (lx.linux-rooted-result-ok? named.operation))
                      (and observed.hashed (!= observed.size length)))
                    (AcquireFailed (ChangedDuringUse))]
                  [else
                    (set! observed.size length)
                    (AcquiredFile observed)]))]))))))

(cfg
  (not windows)
  (define (acquire
    [dir : (& d lx.FsLinuxRootedDirectory)]
    [relative : (& str)]
    [start : i64]
    [buffer : (&mut bytes)]
    [hash? : bool]
    [limit : i64]
    [leaf-directory? : bool]) : Acquired
    (let
      [found : i64 (string.index-of-byte relative start (cast '/' : u8))]
      [end : i64
        (if (and (< found 0) leaf-directory?)
          (string.string-length relative)
          found)]
      (if (< end 0)
        (read-leaf-linux
          dir
          (&
            (string.substring
              relative
              start
              (- (string.string-length relative) start)))
          buffer
          hash?
          limit)
        (with
          ([child
              (lx.linux-rooted-reopen-directory
                dir
                (& (string.substring relative start (- end start)))
                lx.linux-rooted-never-cancelled)
              lx.cleanup-linux-rooted-directory])
          (let
            [opened : lx.FsLinuxRootedResult
              (lx.linux-rooted-directory-result (& child))]
            (cond
              [(not (lx.linux-rooted-result-ok? opened))
                (AcquireFailed (linux-reason opened))]
              [(< found 0) (AcquiredFile (empty-observation))]
              [else
                (acquire
                  (& child)
                  relative
                  (+ end 1)
                  buffer
                  hash?
                  limit
                  leaf-directory?)])))))))

(cfg
  (not windows)
  (define (acquire-beneath
    [root : (& str)]
    [relative : (& str)]
    [buffer : (&mut bytes)]
    [hash? : bool]
    [limit : i64]
    [leaf-directory? : bool]) : Acquired
    (with
      ([dir
          (lx.linux-rooted-open-root root lx.linux-rooted-never-cancelled)
          lx.cleanup-linux-rooted-directory])
      (cond
        [(not
            (lx.linux-rooted-result-ok?
              (lx.linux-rooted-directory-result (& dir))))
          (AcquireFailed (RootUnavailable))]
        [(= (string.string-length relative) 0)
          (AcquiredFile (empty-observation))]
        [else (acquire (& dir) relative 0 buffer hash? limit leaf-directory?)]))))

(cfg
  windows
  (define (windows-reason [result : wx.Outcome]) : RevalidateReason
    (match result
      [(wx.NotFound) (MissingFile)]
      [(or (wx.UnsafeResolution) (wx.CrossVolume)) (EscapesRoot)]
      [(or (wx.WrongKind) (wx.Unsupported) (wx.AttributesUnsupported))
        (UnexpectedNode)]
      [(or (wx.InvalidComponent) (wx.InvalidUtf8 _) (wx.NameTooLong))
        (InvalidPath)]
      [(or (wx.IdentityChanged) (wx.SourceChanged) (wx.LengthMismatch))
        (ChangedDuringUse)]
      [_ (ReadFailed)])))

(cfg
  windows
  (define (stream-windows!
    [reader : (&mut r wx.Reader)]
    [buffer : (&mut bytes)]
    [hash? : bool]
    [limit : i64]) : Acquired
    (let
      [observed : ToolchainFileObservation (empty-observation)]
      [state : sha.Sha256State (sha.new)]
      (set! observed.hashed hash?)
      (while (not (stream-done? (& observed) limit))
        (match (wx.read-into!
          reader
          buffer
          (request (& observed))
          wx.never-cancel)
          [(wx.Progress count)
            (unless
              (absorb! (&mut observed) (&mut state) buffer count)
              (return (AcquireFailed (ReadFailed))))]
          [(wx.EndOfFile) (break)]
          [(wx.ReadError why) (return (AcquireFailed (windows-reason why)))]
          [_ (return (AcquireFailed (ReadFailed)))]))
      (if (finish-hash! (&mut observed) (&mut state))
        (AcquiredFile observed)
        (AcquireFailed (ReadFailed))))))

(cfg
  windows
  (define (read-leaf-windows
    [dir : (& d wx.Directory)]
    [name : (& str)]
    [buffer : (&mut bytes)]
    [hash? : bool]
    [limit : i64]) : Acquired
    (with
      ([reader (wx.open-reader dir name 255 wx.never-cancel) wx.drop-reader])
      (let
        [status : wx.Status (wx.reader-status (& reader))]
        [opened : wx.Outcome status.operation]
        (unless
          (wx.ok-outcome? opened)
          (return (AcquireFailed (windows-reason opened))))
        (let
          [before : wx.SourceSnapshot
            (wx.source-snapshot (& reader) wx.never-cancel)]
          [length : i64 (wx.source-length (& before))]
          (unless
            (wx.ok-outcome? (wx.source-result (& before)))
            (return
              (AcquireFailed (windows-reason (wx.source-result (& before))))))
          (when (> length limit) (return (AcquiredFile (oversize length))))
          (match (stream-windows! (&mut reader) buffer hash? limit)
            [(AcquireFailed why) (AcquireFailed why)]
            [(AcquiredFile observed)
              (let
                [after : wx.SourceSnapshot
                  (wx.source-snapshot (& reader) wx.never-cancel)]
                (cond
                  [(or
                      (not
                        (wx.ok-outcome?
                          (wx.source-compare (& before) (& after))))
                      (and observed.hashed (!= observed.size length)))
                    (AcquireFailed (ChangedDuringUse))]
                  [else
                    (set! observed.size length)
                    (AcquiredFile observed)]))]))))))

(cfg
  windows
  (define (acquire
    [dir : (& d wx.Directory)]
    [relative : (& str)]
    [start : i64]
    [buffer : (&mut bytes)]
    [hash? : bool]
    [limit : i64]
    [leaf-directory? : bool]) : Acquired
    (let
      [found : i64 (string.index-of-byte relative start (cast '/' : u8))]
      [end : i64
        (if (and (< found 0) leaf-directory?)
          (string.string-length relative)
          found)]
      (if (< end 0)
        (read-leaf-windows
          dir
          (&
            (string.substring
              relative
              start
              (- (string.string-length relative) start)))
          buffer
          hash?
          limit)
        (with
          ([child
              (wx.reopen-directory
                dir
                (& (string.substring relative start (- end start)))
                255
                wx.never-cancel)
              wx.drop-directory])
          (let
            [status : wx.Status (wx.directory-status (& child))]
            [opened : wx.Outcome status.operation]
            (cond
              [(not (wx.ok-outcome? opened))
                (AcquireFailed (windows-reason opened))]
              [(< found 0) (AcquiredFile (empty-observation))]
              [else
                (acquire
                  (& child)
                  relative
                  (+ end 1)
                  buffer
                  hash?
                  limit
                  leaf-directory?)])))))))

(cfg
  windows
  (define (acquire-beneath
    [root : (& str)]
    [relative : (& str)]
    [buffer : (&mut bytes)]
    [hash? : bool]
    [limit : i64]
    [leaf-directory? : bool]) : Acquired
    (with
      ([dir (wx.open-root root wx.never-cancel) wx.drop-directory])
      (cond
        [(not
            (let
              [status : wx.Status (wx.directory-status (& dir))]
              (wx.ok-outcome? status.operation)))
          (AcquireFailed (RootUnavailable))]
        [(= (string.string-length relative) 0)
          (AcquiredFile (empty-observation))]
        [else (acquire (& dir) relative 0 buffer hash? limit leaf-directory?)]))))

;; True when the head starts with the first `count` bytes of `magic`.
(define (head-is?
  [observed : (& o ToolchainFileObservation)]
  [magic : (& m (Array u8 8))]
  [count : i64]) : bool
  (and
    (>= observed.head-length count)
    (all? [i (iterator.range 0 count)]
      (= (array-ref observed.head i) (array-ref magic i)))))

;: ELF files start with 7f 'E' 'L' 'F'; archives with "!<arch>\n".
(define (shape-ok?
  [shape : (& FileShape)]
  [observed : (& o ToolchainFileObservation)]) : bool
  (match shape
    [(ElfFile)
      (head-is?
        observed
        (&
          (array
            (cast 127 : u8)
            (cast 69 : u8)
            (cast 76 : u8)
            (cast 70 : u8)
            (cast 0 : u8)
            (cast 0 : u8)
            (cast 0 : u8)
            (cast 0 : u8)))
        4)]
    [(ArchiveFile)
      (head-is?
        observed
        (&
          (array
            (cast 33 : u8)
            (cast 60 : u8)
            (cast 97 : u8)
            (cast 114 : u8)
            (cast 99 : u8)
            (cast 104 : u8)
            (cast 62 : u8)
            (cast 10 : u8)))
        8)]
    [(or (AnyFile) (DirectoryNode)) true]))

(define (digest-ok?
  [content : (& n.ExpectedContent)]
  [observed : (& o ToolchainFileObservation)]) : bool
  (match content
    [(n.UnspecifiedContent) true]
    [(n.ExactContent identity)
      (and
        observed.hashed
        (= identity.algorithm-version (cast 1 : u32))
        (all? [i (iterator.range 0 32)]
          (= (array-ref identity.sha256 i) (array-ref observed.sha256 i))))]))

(define (judge
  [seal : (& s ToolchainFileSeal)]
  [observed : (& o ToolchainFileObservation)]
  [hash? : bool]) : RevalidateReason
  ;; A row that had to be hashed but outran its read limit is over the limit:
  ;; an unhashed row never passes a hash.
  (cond
    [(and (>= seal.size 0) (!= seal.size observed.size)) (WrongSize)]
    [(or (> observed.size max-file-bytes) (and hash? (not observed.hashed)))
      (LimitExceeded)]
    [(not (shape-ok? (& seal.shape) observed)) (WrongShape)]
    [(not (digest-ok? (& seal.content) observed)) (WrongDigest)]
    [else (ReadFailed)]))

(define (passes?
  [seal : (& s ToolchainFileSeal)]
  [observed : (& o ToolchainFileObservation)]
  [hash? : bool]) : bool
  (and
    (or (< seal.size 0) (= seal.size observed.size))
    (<= observed.size max-file-bytes)
    (or observed.hashed (not hash?))
    (shape-ok? (& seal.shape) observed)
    (digest-ok? (& seal.content) observed)))

;: The seals of every file, tool and default search row a sealed profile
;: names, in profile order: files, tools, then search directories. An object
;: or shared object must be ELF and an archive an archive; every row keeps
;: its sealed content, a tool its size; a search row must stay a real
;: directory beneath its root.
(define (profile-seals [profile : (& p n.NativeToolchainProfile)]) : (__tl_dyn-array
    ToolchainFileSeal)
  (let
    [files : i64 (array-length (& profile.files))]
    [out : (__tl_dyn-array ToolchainFileSeal)
      (__tl_make-array
        ToolchainFileSeal
        (+
          files
          (array-length (& profile.tools))
          (array-length (& profile.search-roots))))]
    (for [i (iterator.range 0 files)]
      (let
        [path : (& p n.NativePathRef) (& (array-ref profile.files i).path)]
        (set!
          (array-ref out i)
          (ToolchainFileSeal
            (string.copy (& path.root-id))
            (string.copy (& path.relative))
            (match path.kind
              [(or (n.ObjectFile) (n.SharedObjectFile)) (ElfFile)]
              [(n.StaticArchiveFile) (ArchiveFile)]
              [_ (AnyFile)])
            -1
            (clone.deep path.content)))))
    (for [i (iterator.range 0 (array-length (& profile.tools)))]
      (let
        [tool : (& p n.ProfileTool) (& (array-ref profile.tools i))]
        (set!
          (array-ref out (+ files i))
          (ToolchainFileSeal
            (string.copy (& tool.root-id))
            (string.copy (& tool.relative))
            (ElfFile)
            (cast tool.size : i64)
            (n.ExactContent (clone.deep tool.content))))))
    (let
      [base : i64 (+ files (array-length (& profile.tools)))]
      (for [i (iterator.range 0 (array-length (& profile.search-roots)))]
        (set!
          (array-ref out (+ base i))
          (directory-seal (& (array-ref profile.search-roots i))))))
    out))

;: The seal of one default search directory.
(define (directory-seal [row : (& p n.ProfileSearchRoot)]) : ToolchainFileSeal
  (ToolchainFileSeal
    (string.copy (& row.root-id))
    (string.copy (& row.relative))
    (DirectoryNode)
    -1
    (n.UnspecifiedContent)))

;: Acquire, read and check every row beneath its bound root. A row is hashed
;: in full when it declares a digest or `hash-all?` asks; otherwise only its
;: head is read and its size comes from the acquired file's snapshot. The
;: hashed rows together read at most `budget` bytes (`max-total-bytes` in
;: use), and a row that must be hashed past it fails as over the limit. Any
;: failure returns the first failing row and no partial inventory.
(define (revalidate
  [bindings : (& b ToolchainRootBindings)]
  [seals : (& s (__tl_dyn-array ToolchainFileSeal))]
  [hash-all? : bool]
  [budget : i64]) : ToolchainInventory
  (match (validate bindings seals)
    [(InventoryRejected why) (return (InventoryRejected why))]
    [_ unit])
  (let
    [out : (__tl_dyn-array ToolchainFileObservation)
      (__tl_make-array ToolchainFileObservation (array-length seals))]
    [buffer : byte_buf.ByteBuf
      (byte_buf.from-array (__tl_make-array u8 buffer-bytes))]
    [view : (&mut buffer bytes) (byte_buf.as-mut-bytes (&mut buffer))]
    [total : i64 0]
    (for [i (iterator.range 0 (array-length seals))]
      (let
        [seal : (& s ToolchainFileSeal) (& (array-ref (deref seals) i))]
        [root : (& b n.NativeRootBinding)
          (& (array-ref bindings.roots (bound-root bindings (& seal.root-id))))]
        [hash? : bool
          (and
            (not (directory? (& seal.shape)))
            (or
              hash-all?
              (match (& seal.content)
                [(n.ExactContent _) true]
                [_ false])))]
        [limit : i64
          (if (>= seal.size 0)
            seal.size
            (if (< (- budget total) max-file-bytes)
              (- budget total)
              max-file-bytes))]
        (match (acquire-beneath
          (& root.host-path)
          (& seal.relative)
          view
          hash?
          limit
          (directory? (& seal.shape)))
          [(AcquireFailed why)
            (return (reject i (& seal.root-id) (& seal.relative) why))]
          [(AcquiredFile observed)
            (unless
              (passes? seal (& observed) hash?)
              (return
                (reject
                  i
                  (& seal.root-id)
                  (& seal.relative)
                  (judge seal (& observed) hash?))))
            (when observed.hashed (+= total observed.size))
            (when
              (> total budget)
              (return
                (reject i (& seal.root-id) (& seal.relative) (LimitExceeded))))
            (set! (array-ref out i) observed)])))
    (InventoryAdmitted out)))