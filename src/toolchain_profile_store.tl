;# Persisted sealed toolchain profiles (#11469, #7368). One record holds one
;# admitted profile's canonical frame and the machine-local bindings of its
;# logical roots under a caller-defined key text; a reader gets either a
;# record whose key, versions, digest and canonical frame all check, or a
;# stale reason, never a partial or mixed pair. A record is published by a
;# create-only stage beside the entry, flushed and closed, then atomically
;# renamed over it, so a concurrent writer of the same entry leaves one
;# complete record. Loading never runs a tool: every use of a loaded profile
;# still revalidates each sealed file (`toolchain_profile_revalidate`).
;#
;# Limitation: only the driver's own bytes and the sealed files are checked.
;# While those are unchanged, a toolchain installed later that the driver would
;# now prefer (a newer GCC for Clang), or a wrapper driver pointed at another
;# compiler, goes unnoticed. Deleting the entry forces rediscovery.
;#
;# Record v1, little-endian: the 8-byte magic `TLTCPROF`, then u32 store
;# version, u32 bindings version, the key text, the profile frame, a u32 root
;# count and each root's id and host path (every text and the frame a u32
;# length and its bytes), then the SHA-256 of everything before it.
(import native_link_manifest_types as n)
(import native_link_manifest_core as core)
(import native_link_manifest_profile_codec as profile_codec)
(import toolchain_profile_revalidate as rv)
(import user_config_core as user_config)
(import stdlib.byte_buf)
(import stdlib.crypto_sha256 as sha)
(import stdlib.env)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.str_cat_runtime as cat)

(define store-version : u32
  (cast 1 : u32))
(define magic : String
  "TLTCPROF")

;: Largest record a reader accepts.
(define max-record-bytes : i64
  16777216)

;: A loaded record: its key, the decoded profile, its canonical frame and
;: bindings.
(defstruct StoredProfile
  (key String)
  (profile n.NativeToolchainProfile)
  (frame (__tl_dyn-array u8))
  (bindings rv.ToolchainRootBindings))

(defenum LoadResult
  (Loaded StoredProfile)
  (Stale String))

;; Record encoding.
(define (put-u32 [buf : byte_buf.ByteBuf] [value : u32]) : byte_buf.ByteBuf
  (let
    [out : byte_buf.ByteBuf buf]
    [v : i64 (cast value : i64)]
    (for [i (iterator.range 0 4)]
      (set! out (byte_buf.push out (cast (bit-and (shr v (* 8 i)) 255) : u8))))
    out))

(define (put-bytes [buf : byte_buf.ByteBuf] [data : (& bytes)]) : byte_buf.ByteBuf
  (byte_buf.append-bytes
    (put-u32 buf (cast (byte_buf.bytes-length data) : u32))
    data))

(define (put-text [buf : byte_buf.ByteBuf] [text : (& str)]) : byte_buf.ByteBuf
  (put-bytes buf (byte_buf.str-as-bytes text)))

;: The record bytes of `frame` and `bindings` under `key`.
(define (encode-record
  [key : (& str)]
  [frame : (& (__tl_dyn-array u8))]
  [bindings : (& b rv.ToolchainRootBindings)]) : byte_buf.ByteBuf
  (let
    [buf : byte_buf.ByteBuf (byte_buf.from-string (string.copy (& magic)))]
    [frame-buf : byte_buf.ByteBuf (byte_buf.from-array (copy-array frame))]
    (set! buf (put-u32 buf store-version))
    (set! buf (put-u32 buf bindings.version))
    (set! buf (put-text buf key))
    (set! buf (put-bytes buf (byte_buf.as-bytes (& frame-buf))))
    (set! buf (put-u32 buf (cast (array-length bindings.roots) : u32)))
    (for [i (iterator.range 0 (array-length bindings.roots))]
      (let
        [root : (& b n.NativeRootBinding) (& (array-ref bindings.roots i))]
        (set! buf (put-text buf (& root.root-id)))
        (set! buf (put-text buf (& root.host-path)))))
    (match (sha.digest (byte_buf.as-bytes (& buf)))
      [(Sha256FinalizeOk digest)
        (let
          [sum : (Array u8 32) (sha.digest-bytes (& digest))]
          (for [i (iterator.range 0 32)]
            (set! buf (byte_buf.push buf (array-ref sum i))))
          buf)]
      [_ (byte_buf.new)])))

(define (copy-array [data : (& (__tl_dyn-array u8))]) : (__tl_dyn-array u8)
  (let
    [out : (__tl_dyn-array u8) (__tl_make-array u8 (array-length data))]
    (for [i (iterator.range 0 (array-length data))]
      (set! (array-ref out i) (array-ref data i)))
    out))

;; Record decoding: a cursor over the record body; `at` is -1 once a read ran
;; past the body.
(defstruct Cursor
  (data (__tl_dyn-array u8))
  (end i64)
  (at i64))

(define (take! [c : (&mut Cursor)] [count : i64]) : i64
  (let
    [start : i64 c.at]
    (if (or (< start 0) (< count 0) (> count (- c.end start)))
      (begin
        (set! c.at -1)
        -1)
      (begin
        (set! c.at (+ start count))
        start))))

(define (get-u32 [c : (&mut Cursor)]) : i64
  (let
    [start : i64 (take! c 4)]
    [value : i64 0]
    (when (< start 0) (return -1))
    (for [i (iterator.range 0 4)]
      (set!
        value
        (bit-or value (shl (cast (array-ref c.data (+ start i)) : i64) (* 8 i)))))
    value))

(define (get-bytes [c : (&mut Cursor)]) : (__tl_dyn-array u8)
  (let
    [count : i64 (get-u32 c)]
    [start : i64 (take! c count)]
    (if (< start 0)
      (__tl_make-array u8 0)
      (let
        [out : (__tl_dyn-array u8) (__tl_make-array u8 count)]
        (for [i (iterator.range 0 count)]
          (set! (array-ref out i) (array-ref c.data (+ start i))))
        out))))

(define (get-text [c : (&mut Cursor)]) : String
  (let
    [data : byte_buf.ByteBuf (byte_buf.from-array (get-bytes c))]
    (byte_buf.bytes-to-string (byte_buf.as-bytes (& data)))))

(define (trailer-ok? [data : (& (__tl_dyn-array u8))]) : bool
  (let
    [body : i64 (- (array-length data) 32)]
    [buf : byte_buf.ByteBuf (byte_buf.from-array (copy-array data))]
    (match (sha.digest
      (byte_buf.bytes-slice-view (byte_buf.as-bytes (& buf)) 0 body))
      [(Sha256FinalizeOk digest)
        (let
          [sum : (Array u8 32) (sha.digest-bytes (& digest))]
          (for [i (iterator.range 0 32)]
            (when
              (!= (array-ref sum i) (array-ref data (+ body i)))
              (return false)))
          true)]
      [_ false])))

;; Check the operational half of the record without opening any sealed file.
(define (binding-error
  [profile : (& n.NativeToolchainProfile)]
  [bindings : (& rv.ToolchainRootBindings)]) : String
  (match (rv.validate bindings (& (rv.profile-seals profile)))
    [(InventoryRejected why) (rv.reason-name (& why.reason))]
    [(InventoryAdmitted _) ""]))

;: Decode `data` as a record under any key. The frame must re-encode
;: byte-identically and the bindings must cover every seal.
(define (decode-record [data : (__tl_dyn-array u8)]) : LoadResult
  (let
    [length : i64 (array-length data)]
    (when (< length (+ 8 32)) (return (Stale "record is truncated")))
    (for [i (iterator.range 0 8)]
      (when
        (!=
          (cast (array-ref data i) : i64)
          (cast (string.string-ref (& magic) i) : i64))
        (return (Stale "record magic differs"))))
    (when (not (trailer-ok? (& data))) (return (Stale "record digest differs")))
    (let
      [c : Cursor (Cursor data (- length 32) 8)]
      (when
        (!= (get-u32 (&mut c)) (cast store-version : i64))
        (return (Stale "store version differs")))
      (when
        (!= (get-u32 (&mut c)) (cast rv.bindings-version : i64))
        (return (Stale "bindings version differs")))
      (let
        [key : String (get-text (&mut c))]
        [frame : (__tl_dyn-array u8) (get-bytes (&mut c))]
        [count : i64 (get-u32 (&mut c))]
        [limits : core.NativeLinkLimits (core.default-limits)]
        (when
          (or (< c.at 0) (> count rv.max-rows))
          (return (Stale "record is malformed")))
        (let
          [roots : (__tl_dyn-array n.NativeRootBinding)
            (__tl_make-array n.NativeRootBinding count)]
          (for [i (iterator.range 0 count)]
            (let
              [id : String (get-text (&mut c))]
              [host : String (get-text (&mut c))]
              (set! (array-ref roots i) (n.NativeRootBinding id host))))
          (when (!= c.at c.end) (return (Stale "record is malformed")))
          (match (profile_codec.decode-profile-record (& frame) (& limits.wire))
            [(NativeProfileFailed _) (Stale "profile frame is not canonical")]
            [(NativeProfile profile)
              (let
                [bindings (rv.ToolchainRootBindings rv.bindings-version roots)]
                [why (binding-error (& profile) (& bindings))]
                (if (string.eq (& why) "")
                  (Loaded (StoredProfile key profile frame bindings))
                  (Stale why)))]))))))

;; Entries on disk.
;: Load the record at `path` under any key.
(define (load-any [path : (& str)]) : LoadResult
  (match (fs.try-file-metadata path)
    [(ErrFsMetadata _) (Stale "no record")]
    [(OkFsMetadata metadata)
      (cond
        [(not (fs.file-kind-regular? (fs.metadata-kind metadata)))
          (Stale "record is not a regular file")]
        [(> (fs.metadata-size metadata) max-record-bytes)
          (Stale "record exceeds its byte limit")]
        [else
          (match (io.try-read-file path)
            [(ErrIoBytes _) (Stale "record cannot be read")]
            [(OkIoBytes bytes) (decode-record (byte_buf.to-array bytes))])])]))

;: Load the record at `path` under `key`.
(define (load [path : (& str)] [key : (& str)]) : LoadResult
  (match (load-any path)
    [(Stale why) (Stale why)]
    [(Loaded stored)
      (if (string.eq (& stored.key) key)
        (Loaded stored)
        (Stale "record key differs"))]))

;: The rejection text of the first file `stored` seals that no longer
;: matches its row, or "" when every one does.
(define (stale-file [stored : (& StoredProfile)]) : String
  (match (rv.revalidate
    (& stored.bindings)
    (& (rv.profile-seals (& stored.profile)))
    false
    rv.max-total-bytes)
    [(InventoryRejected why) (rv.rejection-text (& why))]
    [_ ""]))

;: Load the record at `path` under `key` while every file its profile seals
;: still matches its row: the reuse check every use repeats.
(define (load-revalidated [path : (& str)] [key : (& str)]) : LoadResult
  (match (load path key)
    [(Stale why) (Stale why)]
    [(Loaded stored)
      (let
        [stale : String (stale-file (& stored))]
        (if (string.eq (& stale) "")
          (Loaded stored)
          (Stale (cat.str-cat "sealed file changed: " stale))))]))

(define (stage-path [path : (& str)] [attempt : i64]) : String
  (cat.str-cat
    (string.copy path)
    ".stage."
    (string.int->string (fs.process-id))
    "."
    (string.int->string attempt)))

(define (write-stage [stage : (& str)] [data : (& bytes)]) : String
  (match (io.file-open stage (OpenWriteCreateNew))
    [(ErrIoFile why) (io.error-message why)]
    [(OkIoFile handle)
      (let
        [why : String
          (match (io.file-write (& handle) data)
            [(ErrIoUnit why) (io.error-message why)]
            [(OkIoUnit)
              (match (io.file-flush (& handle))
                [(ErrIoUnit why) (io.error-message why)]
                [(OkIoUnit) ""])])]
        (match (io.file-close handle)
          [(ErrIoUnit close-why)
            (if (string.eq (& why) "")
              (io.error-message close-why)
              why)]
          [(OkIoUnit) why]))]))

;: Remove the stages a killed writer left beside the entry at `path`. A
;: concurrent writer whose stage goes fails its rename and keeps no record.
(define (remove-stale-stages! [path : (& str)]) : unit
  (let
    [prefix : String (cat.str-cat (fs.basename path) ".stage.")]
    [dir : String (fs.dirname path)]
    (match (fs.try-read-dir (& dir))
      [(OkIoStringVector names)
        (for [i (iterator.range 0 (fs.string-vector-len (& names)))]
          (let
            [name : String (fs.string-vector-get (& names) i "")]
            (when
              (string.is-string-prefix-at (& name) (& prefix) 0)
              (let
                [_
                  (fs.try-remove-file-if-exists
                    (& (fs.path-join (& dir) (& name))))]
                unit))))]
      [_ unit])))

;: Whether the entry at `path` holds exactly `record`'s bytes.
(define (holds? [path : (& str)] [record : (& byte_buf.ByteBuf)]) : bool
  (match (fs.try-file-metadata path)
    [(ErrFsMetadata _) false]
    [(OkFsMetadata metadata)
      (and
        (fs.file-kind-regular? (fs.metadata-kind metadata))
        (= (fs.metadata-size metadata) (byte_buf.len record))
        (match (io.try-read-file path)
          [(ErrIoBytes _) false]
          [(OkIoBytes held)
            (all? [i (iterator.range 0 (byte_buf.len record))]
              (=
                (byte_buf.get (& held) i (cast 0 : u8))
                (byte_buf.get record i (cast 0 : u8))))]))]))

;: Publish a record at `path` (its directory must exist). The frame must
;: decode as a profile and re-encode byte-identically first; an entry that
;: already holds the same bytes is left untouched (`Unchanged`). Otherwise a
;: create-only stage, flushed and closed, is atomically renamed over it.
(defenum SaveResult
  (Saved)
  (Unchanged)
  (SaveFailed String))

(define (save!
  [path : (& str)]
  [key : (& str)]
  [frame : (& (__tl_dyn-array u8))]
  [bindings : (& rv.ToolchainRootBindings)]) : SaveResult
  (let
    [limits : core.NativeLinkLimits (core.default-limits)]
    [why : String "cannot stage the record"]
    (match (profile_codec.decode-profile-record frame (& limits.wire))
      [(NativeProfileFailed _)
        (return (SaveFailed "profile frame is not canonical"))]
      [(NativeProfile profile)
        (let
          [problem (binding-error (& profile) bindings)]
          (unless (string.eq (& problem) "") (return (SaveFailed problem))))])
    (let
      [record : byte_buf.ByteBuf (encode-record key frame bindings)]
      (when
        (byte_buf.empty? (& record))
        (return (SaveFailed "cannot encode the record")))
      (when (holds? path (& record)) (return (Unchanged)))
      (remove-stale-stages! path)
      (for [attempt (iterator.range 0 8)]
        (let
          [stage : String (stage-path path attempt)]
          (set! why (write-stage (& stage) (byte_buf.as-bytes (& record))))
          (when
            (string.eq (& why) "")
            (return
              (match (fs.try-atomic-replace (& stage) path)
                [(OkIoUnit) (Saved)]
                [(ErrIoUnit replace-why)
                  (let
                    [_ (fs.try-remove-file-if-exists (& stage))]
                    (SaveFailed (io.error-message replace-why)))])))
          (let
            [_ (fs.try-remove-file-if-exists (& stage))]
            unit)))
      (SaveFailed why))))

;: Create `dir` and each missing ancestor; false when it is not a directory
;: afterwards. A symbolic link to a directory, as a relocated `~/.cache` is,
;: counts as one.
(define (ensure-dir [dir : (& str)]) : bool
  (let
    [parent : String (fs.dirname dir)]
    (unless
      (or
        (= (fs.file-kind-status dir) fs.fs-file-kind-directory-code)
        (string.eq (& parent) dir)
        (string.eq (& parent) ""))
      (when
        (ensure-dir (& parent))
        (let
          [_ (fs.try-mkdir-if-missing dir)]
          unit)))
    (= (fs.file-kind-status dir) fs.fs-file-kind-directory-code)))

(define (absolute? [path : (& str)]) : bool
  (and (> (string.string-length path) 0) (fs.path-absolute? path)))

;: The rebuildable entries' directory under the user cache root
;: (`$XDG_CACHE_HOME`, else `$HOME/.cache`; `%LOCALAPPDATA%` on Windows),
;: created on demand; "" when no absolute root exists or it cannot be made.
(define (cache-dir) : String
  (let
    [base : String
      (cfg
        windows
        (env.var-value "LOCALAPPDATA")
        (let
          [xdg : String (env.var-value "XDG_CACHE_HOME")]
          [home : String (env.var-value "HOME")]
          (cond
            [(absolute? (& xdg)) xdg]
            [(absolute? (& home)) (fs.path-join (& home) ".cache")]
            [else (string.copy "")])))]
    (if (absolute? (& base))
      (let
        [dir : String (fs.path-join (& base) "typelisp/toolchain-profiles/v1")]
        (if (ensure-dir (& dir))
          dir
          ""))
      "")))

;: The imported profiles' directory beside the machine-local user
;: configuration (`$XDG_CONFIG_HOME/typelisp`, else `$HOME/.config/typelisp`;
;: `%APPDATA%\typelisp` on Windows), created on demand when `create?`; ""
;: when no absolute root exists or it cannot be made.
(define (config-dir [create? : bool]) : String
  (let
    [config : String (user_config.user-config-path)]
    (if (string.eq (& config) "")
      ""
      (let
        [dir : String
          (fs.path-join (& (fs.dirname (& config))) "toolchain-profiles")]
        (if (or (not create?) (ensure-dir (& dir)))
          dir
          "")))))

;: The key of an explicitly imported profile: its id and output mode.
(define (import-key [profile-id : (& str)] [mode : (& str)]) : String
  (cat.str-cat
    "import profile "
    (string.copy profile-id)
    " mode "
    (string.copy mode)))

;: The entry path for `name` in `dir`: a hex SHA-256 of the name keeps any
;: host spelling out of the file name.
(define (entry-path [dir : (& str)] [name : (& str)] [suffix : (& str)]) : String
  (match (sha.digest (byte_buf.str-as-bytes name))
    [(Sha256FinalizeOk digest)
      (fs.path-join
        dir
        (&
          (cat.str-cat
            (sha.to-hex (& digest))
            "."
            (string.copy suffix)
            ".profile")))]
    [_ ""]))