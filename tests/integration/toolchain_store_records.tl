;; The sealed toolchain profile store (#11469): a record round-trips its
;; canonical profile frame and root bindings under its key; another key, a
;; changed store version, a flipped or truncated byte and a noncanonical frame
;; are stale; a frame holding another tree fails to decode; a noncanonical
;; frame is never stored and an identical save is a no-op; a changed sealed
;; file makes the record stale for reuse; a rewrite publishes the new record
;; and leaves no stage, a killed writer's
;; included. No toolchain runs.
(import native_link_manifest_types as n)
(import native_link_manifest_codec as codec)
(import native_link_manifest_core as core)
(import native_link_manifest_binary as binary)
(import native_link_manifest_binary_reader as reader)
(import native_link_manifest_profile_codec as profile_codec)
(import native_link_manifest_wire as wire)
(import native_link_manifest_profiles as profiles)
(import toolchain_profile_revalidate as rv)
(import toolchain_profile_store as profile_store)
(import stdlib.byte_buf)
(import stdlib.crypto_sha256 as sha)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.process)
(import stdlib.string)
(import stdlib.str_cat)

(define (check [ok : bool] [message : String]) : i64
  (if ok
    0
    (begin
      (io.eprintln "{}" message)
      1)))

(define (write! [path : (& str)] [data : (& str)]) : i64
  (check
    (io.result-unit-ok? (io.try-write-file path (byte_buf.str-as-bytes data)))
    (str_cat.str-cat "cannot write " (string.copy path))))

(define (digest [data : (& str)]) : n.ContentIdentity
  (match (sha.digest (byte_buf.str-as-bytes data))
    [(sha.Sha256FinalizeOk value)
      (n.ContentIdentity (cast 1 : u32) (sha.digest-bytes (& value)))]
    [_ (n.ContentIdentity (cast 1 : u32) (make-array u8 32))]))

(define archive : String
  "!<arch>\nlibc archive members")

;; The freestanding Linux profile sealing one archive beneath `sysroot`.
(define (profile) : n.NativeToolchainProfile
  (let
    [value : n.NativeToolchainProfile
      (profiles.freestanding-profile (n.LinuxX86_64))]
    (set!
      value.files
      (__tl_make-array
        (n.ProfileFile
          "libc-a"
          (n.NativePathRef
            "sysroot"
            "usr/lib/libc.a"
            (n.StaticArchiveFile)
            (n.ExactContent (digest (& archive)))))))
    value))

(define (frame [value : (& n.NativeToolchainProfile)]) : (__tl_dyn-array u8)
  (let
    [limits : core.NativeLinkLimits (core.default-limits)]
    (match (codec.encode-profile-record value (& limits.wire))
      [(codec.NativeBytes data) data]
      [_ (__tl_make-array u8 0)])))

(define (bindings [root : (& str)]) : rv.ToolchainRootBindings
  (rv.ToolchainRootBindings
    rv.bindings-version
    (__tl_make-array (n.NativeRootBinding "sysroot" (string.copy root)))))

(define (stale-why [result : profile_store.LoadResult]) : String
  (match result
    [(Stale why) why]
    [(Loaded _) "loaded"]))

(define (saved [result : profile_store.SaveResult]) : String
  (match result
    [(Saved) "saved"]
    [(Unchanged) "unchanged"]
    [(SaveFailed why) why]))

(define (read-record [path : (& str)]) : byte_buf.ByteBuf
  (match (io.try-read-file path)
    [(OkIoBytes bytes) bytes]
    [_ (byte_buf.new)]))

(define (write-bytes! [path : (& str)] [data : (& byte_buf.ByteBuf)]) : i64
  (check
    (io.result-unit-ok? (io.try-write-file path (byte_buf.as-bytes data)))
    (str_cat.str-cat "cannot write " (string.copy path))))

;; `data` with its trailing digest recomputed over the body.
(define (resealed [data : byte_buf.ByteBuf]) : byte_buf.ByteBuf
  (let
    [body : i64 (- (byte_buf.len (& data)) 32)]
    [out : byte_buf.ByteBuf
      (byte_buf.from-bytes-range (byte_buf.as-bytes (& data)) 0 body)]
    (match (sha.digest (byte_buf.as-bytes (& out)))
      [(sha.Sha256FinalizeOk value)
        (let
          [sum : (Array u8 32) (sha.digest-bytes (& value))]
          (for [i (iterator.range 0 32)]
            (set! out (byte_buf.push out (array-ref sum i))))
          out)]
      [_ out])))

;; The enum value `name` carrying `payload`.
(define (enum-value [name : String] [payload : wire.ValueList]) : wire.Value
  (wire.finish-fields
    (wire.prepend-field
      (wire.Field "payload" (wire.finish-values payload))
      (wire.prepend-field
        (wire.Field "tag" (wire.ByteString name))
        (wire.object-empty)))))

;; The record `tree` with field `key` set to `value`.
(define (with-field
  [tree : (& wire.Value)]
  [key : (& str)]
  [value : (& wire.Value)]) : wire.Value
  (match tree
    [(wire.Record items)
      (let
        [fields : wire.FieldList (wire.object-empty)]
        (for [i (iterator.range 0 items.len)]
          (let
            [field : wire.Field
              (wire.clone-field (& (array-ref items.slots i)))]
            (when
              (string.eq (& field.key) key)
              (set! field.value (wire.clone-value value)))
            (set! fields (wire.prepend-field field fields))))
        (wire.finish-fields fields))]
    [_ (wire.Null)]))

;; Why the profile record holding `tree` does not decode.
(define (schema-error [tree : (& wire.Value)]) : String
  (let
    [limits : core.NativeLinkLimits (core.default-limits)]
    (match (binary.encode tree (binary.ProfileDocument) (& limits.wire))
      [(binary.Encoded data)
        (match (profile_codec.decode-profile-record (& data) (& limits.wire))
          [(profile_codec.NativeProfile _) "decoded"]
          [(profile_codec.NativeProfileFailed (codec.SchemaError why)) why]
          [_ "another failure"])]
      [_ "not encodable"])))

(define (rejects
  [canonical : (& wire.Value)]
  [key : (& str)]
  [value : wire.Value]
  [expected : (& str)]) : i64
  (let
    [why : String (schema-error (& (with-field canonical key (& value))))]
    (check
      (string.eq (& why) expected)
      (str_cat.str-cat (string.copy key) ": " why))))

;; A well-formed frame whose tree is not a profile fails with its first
;; mismatch.
(define (schema-cases [canonical : (& (__tl_dyn-array u8))]) : i64
  (let
    [limits : core.NativeLinkLimits (core.default-limits)]
    (match (reader.decode canonical (binary.ProfileDocument) (& limits.wire))
      [(reader.DecodeFailed _) (check false "the canonical frame reads")]
      [(reader.Decoded tree)
        (let
          [empty : wire.Value (wire.finish-fields (wire.object-empty))]
          (+
            (check
              (string.eq
                (& (schema-error (& empty)))
                "native link wire: missing field")
              "an empty record misses its fields")
            (rejects
              (& tree)
              "schema-version"
              (wire.ByteString "x")
              "native link wire: integer out of range")
            (rejects
              (& tree)
              "id"
              (wire.Null)
              "native link wire: expected byte string")
            (rejects
              (& tree)
              "files"
              (wire.Null)
              "native link wire: expected sequence")
            (rejects
              (& tree)
              "files"
              (wire.finish-values
                (wire.prepend-value (wire.Null) (wire.sequence-empty)))
              "native link wire: expected record")
            (rejects
              (& tree)
              "target"
              (enum-value "LinuxX86" (wire.sequence-empty))
              "serialize: unknown enum tag")
            (rejects
              (& tree)
              "target"
              (enum-value
                "LinuxX86_64"
                (wire.prepend-value (wire.Null) (wire.sequence-empty)))
              "serialize: enum payload length mismatch")))])))

;; Bypass save! to exercise a correctly checksummed but unusable record.
(define (bad-bindings
  [path : (& str)]
  [canonical : (& (__tl_dyn-array u8))]
  [roots : rv.ToolchainRootBindings]
  [expected : String]) : i64
  (let
    [record (profile_store.encode-record "key one" canonical (& roots))]
    [write-result (profile_store.save! path "key one" canonical (& roots))]
    [read-result (profile_store.decode-record (byte_buf.to-array record))]
    (+
      (check
        (string.eq (& (saved write-result)) (& expected))
        (str_cat.str-cat "save must reject " (string.copy (& expected))))
      (check
        (string.eq (& (stale-why read-result)) (& expected))
        (str_cat.str-cat "decode must reject " expected)))))

(define (cases [dir : (& str)]) : i64
  (let
    [failures : i64 0]
    [sys : String (str_cat.str-cat (string.copy dir) "/sys")]
    [libc : String (str_cat.str-cat (string.copy dir) "/sys/usr/lib/libc.a")]
    [entry : String (profile_store.entry-path dir "/usr/bin/cc" "dyn-nonpie")]
    [value : n.NativeToolchainProfile (profile)]
    [canonical : (__tl_dyn-array u8) (frame (& value))]
    [roots : rv.ToolchainRootBindings (bindings (& sys))]
    (+= failures (check (> (array-length canonical) 0) "profile frame encodes"))
    (+= failures (schema-cases (& canonical)))
    (+=
      failures
      (bad-bindings
        (& entry)
        (& canonical)
        (bindings "relative")
        "invalid-binding"))
    (+=
      failures
      (bad-bindings
        (& entry)
        (& canonical)
        (rv.ToolchainRootBindings
          rv.bindings-version
          (__tl_make-array n.NativeRootBinding 0))
        "missing-binding"))
    (+=
      failures
      (bad-bindings
        (& entry)
        (& canonical)
        (rv.ToolchainRootBindings
          rv.bindings-version
          (__tl_make-array
            (n.NativeRootBinding "sysroot" (string.copy (& sys)))
            (n.NativeRootBinding "sysroot" (string.copy (& sys)))))
        "duplicate-binding"))
    (+=
      failures
      (check
        (not (io.file-exists? (string.copy (& entry))))
        "rejected saves publish nothing"))
    (+=
      failures
      (check
        (string.eq
          (&
            (saved
              (profile_store.save! (& entry) "key one" (& canonical) (& roots))))
          "saved")
        "save"))
    (+=
      failures
      (check
        (string.eq
          (&
            (saved
              (profile_store.save! (& entry) "key one" (& canonical) (& roots))))
          "unchanged")
        "an identical save leaves the entry untouched"))
    (+=
      failures
      (check
        (not
          (io.file-exists?
            (str_cat.str-cat
              (string.copy (& entry))
              ".stage."
              (string.int->string (fs.process-id))
              ".0")))
        "the stage is renamed away"))
    (match (profile_store.load (& entry) "key one")
      [(Loaded stored)
        (+=
          failures
          (check
            (codec.bytes-equal? (& stored.frame) (& canonical))
            "the frame round-trips"))
        (+=
          failures
          (check
            (and
              (= (array-length stored.profile.files) 1)
              (string.eq (& (array-ref stored.profile.files 0).id) "libc-a"))
            "the profile decodes"))
        (+=
          failures
          (check
            (and
              (= (array-length stored.bindings.roots) 1)
              (string.eq
                (& (array-ref stored.bindings.roots 0).host-path)
                (& sys)))
            "the bindings round-trip"))]
      [(Stale why) (+= failures (check false (str_cat.str-cat "load: " why)))])
    (+=
      failures
      (check
        (string.eq
          (& (stale-why (profile_store.load-revalidated (& entry) "key one")))
          "loaded")
        "every sealed file matches"))
    (+=
      failures
      (check
        (string.eq
          (& (stale-why (profile_store.load (& entry) "key two")))
          "record key differs")
        "another key is stale"))
    (+=
      failures
      (check
        (string.eq
          (&
            (stale-why
              (profile_store.load
                (& (str_cat.str-cat (string.copy dir) "/none"))
                "key one")))
          "no record")
        "a missing record is stale"))
    ;; A changed sealed file: the record still loads, but is stale for reuse.
    (+= failures (write! (& libc) "!<arch>\nlibc archive member5"))
    (+=
      failures
      (check
        (string.is-string-prefix-at
          (& (stale-why (profile_store.load-revalidated (& entry) "key one")))
          "sealed file changed: "
          0)
        "a changed sealed file is stale for reuse"))
    (+=
      failures
      (check
        (string.eq
          (& (stale-why (profile_store.load (& entry) "key one")))
          "loaded")
        "the record itself is intact"))
    (+= failures (write! (& libc) (& archive)))
    ;; Byte damage.
    (let
      [good : byte_buf.ByteBuf (read-record (& entry))]
      [length : i64 (byte_buf.len (& good))]
      [flipped : byte_buf.ByteBuf
        (byte_buf.from-bytes (byte_buf.as-bytes (& good)))]
      [versioned : byte_buf.ByteBuf
        (byte_buf.from-bytes (byte_buf.as-bytes (& good)))]
      (set!
        flipped
        (byte_buf.set!
          flipped
          (/ length 2)
          (cast
            (bit-xor
              (cast (byte_buf.get (& good) (/ length 2) (cast 0 : u8)) : i64)
              1)
            : u8)))
      (+= failures (write-bytes! (& entry) (& flipped)))
      (+=
        failures
        (check
          (string.eq
            (& (stale-why (profile_store.load (& entry) "key one")))
            "record digest differs")
          "a flipped byte is stale"))
      (let
        [cut : byte_buf.ByteBuf
          (byte_buf.from-bytes-range
            (byte_buf.as-bytes (& good))
            0
            (- length 1))]
        (+= failures (write-bytes! (& entry) (& cut)))
        (+=
          failures
          (check
            (string.eq
              (& (stale-why (profile_store.load (& entry) "key one")))
              "record digest differs")
            "a truncated record is stale")))
      (set! versioned (byte_buf.set! versioned 8 (cast 2 : u8)))
      (set! versioned (resealed versioned))
      (+= failures (write-bytes! (& entry) (& versioned)))
      (+=
        failures
        (check
          (string.eq
            (& (stale-why (profile_store.load (& entry) "key one")))
            "store version differs")
          "another store version is stale")))
    ;; A frame that is not a canonical profile record.
    (let
      [bogus : (__tl_dyn-array u8) (__tl_make-array u8 3)]
      (+=
        failures
        (check
          (string.eq
            (&
              (saved
                (profile_store.save! (& entry) "key one" (& bogus) (& roots))))
            "profile frame is not canonical")
          "a bogus frame is never stored"))
      (+=
        failures
        (write-bytes!
          (& entry)
          (& (profile_store.encode-record "key one" (& bogus) (& roots)))))
      (+=
        failures
        (check
          (string.eq
            (& (stale-why (profile_store.load (& entry) "key one")))
            "profile frame is not canonical")
          "a noncanonical frame is stale")))
    ;; A rewrite replaces the entry and removes a killed writer's stage.
    (let
      [killed : String (str_cat.str-cat (string.copy (& entry)) ".stage.1.0")]
      (+= failures (write! (& killed) "partial"))
      (+=
        failures
        (check
          (string.eq
            (&
              (saved
                (profile_store.save!
                  (& entry)
                  "key two"
                  (& canonical)
                  (& roots))))
            "saved")
          "rewrite"))
      (+=
        failures
        (check
          (not (io.file-exists? (string.copy (& killed))))
          "a killed writer's stage is removed")))
    (+=
      failures
      (check
        (string.eq
          (& (stale-why (profile_store.load-revalidated (& entry) "key two")))
          "loaded")
        "the rewritten record loads"))
    failures))

(define (main) : i64
  (match (fs.try-create-temp-dir "typelisp-toolchain-profile-store")
    [(OkIoString dir)
      (let
        [failures : i64 0]
        (for [step (iterator.range 0 3)]
          (let
            [path : String
              (str_cat.str-cat
                (string.copy (& dir))
                (match step
                  [0 "/sys"]
                  [1 "/sys/usr"]
                  [_ "/sys/usr/lib"]))]
            (+=
              failures
              (check (io.result-unit-ok? (fs.try-mkdir (& path))) path))))
        (+=
          failures
          (write!
            (& (str_cat.str-cat (string.copy (& dir)) "/sys/usr/lib/libc.a"))
            (& archive)))
        (+= failures (cases (& dir)))
        (+=
          failures
          (check
            (match (process.output
              (process.command
                "/bin/rm"
                (process.args-cons
                  "-rf"
                  (process.args-single (string.copy (& dir))))))
              [(process.OkProcessOutput out) (= out.status 0)]
              [_ false])
            "remove the temporary directory"))
        (if (= failures 0)
          42
          1))]
    [(ErrIoString _) 1]))