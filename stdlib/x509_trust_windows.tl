;# Windows system trust anchors read from the registry stores behind `Root`.
;#
;# `system-anchors` reads the six physical stores of the current user's logical
;# Root store, in this order:
;# `HKCU\Software\Microsoft\SystemCertificates\Root`,
;# `HKCU\Software\Policies\Microsoft\SystemCertificates\Root`,
;# `HKLM\SOFTWARE\Microsoft\SystemCertificates\ROOT`,
;# `HKLM\SOFTWARE\Microsoft\SystemCertificates\AuthRoot`,
;# `HKLM\SOFTWARE\Policies\Microsoft\SystemCertificates\Root` and
;# `HKLM\SOFTWARE\Microsoft\EnterpriseCertificates\Root`. Each `Certificates`
;# subkey holds one element in its `Blob` value. Subkey names (SHA-1
;# thumbprints) are opaque and never verified; identity is the exact DER.
;#
;# A certificate whose DER is in any `Disallowed` store under the same roots is
;# removed. The `Flags` value of
;# `HKLM\SOFTWARE\Policies\Microsoft\SystemCertificates\Root\ProtectedRoots`
;# is honoured: `CERT_PROT_ROOT_DISABLE_CURRENT_USER_FLAG` (0x1) drops the
;# HKCU Root store, and `CERT_PROT_ROOT_DISABLE_LM_AUTH_FLAG` (0x8) drops
;# HKLM AuthRoot.
;#
;# A missing key is an empty store. A denied, unreadable or malformed store is
;# an error naming the store; it never becomes an empty set. Windows adds roots
;# from Microsoft's list only during CryptoAPI chain building, so the registry
;# holds just the roots this machine has already fetched. Nothing is fetched
;# here: a chain that ends at an absent root fails; pass it as an explicit
;# anchor instead.
;#
;# A `Blob` is a sequence of property records: `u32` property id, `u32`
;# reserved word (1 in the captured fixture), `u32` byte length, then the bytes.
;# Exactly one `CERT_CERT_PROP_ID` (32) holds the DER. Root-program restrictions
;# come back on the anchor. An EKU list (9) limits the approved usages.
;# Disallowed FILETIME (104) and EKU (122) govern validation time. NotBefore
;# FILETIME (126) and EKU (127) govern leaf issuance time. Each pair is scoped
;# to the element it came from. Unsupported or undecodable restrictions
;# exclude every copy of the exact DER and are listed in `excluded`. Other
;# properties are skipped.
;#
;# Registry access goes through an injected `Registry` value, so tests run on
;# any host with fake hives and no state is process-global.
;#
;# ```typelisp
;# (import stdlib.byte_buf)
;# (import stdlib.x509_trust_windows as windows)
;# (define (main) : i64
;#   (let [blob : byte_buf.ByteBuf (byte_buf.new)]
;#     (match (windows.parse-element (byte_buf.as-bytes (& blob)))
;#       [(windows.ElementMalformed _) 42]
;#       [_ 1])))
;# ```
(import stdlib.asn1_der as der)
(import stdlib.byte_buf)
(import stdlib.iterator)
(import stdlib.str_cat)
(import stdlib.sort)
(import stdlib.string)
(import stdlib.vector)
(import stdlib.x509)
(import stdlib.x509_trust as trust)
(import (vector.vector String) as strings)
(import (sort.vec String) as string-sort)
(import (vector.vector byte_buf.ByteBuf core) as ders)
(import (vector.vector trust.Restriction core) as restrictions)

;: `CERT_CERT_PROP_ID`: the encoded certificate.
(define cert-prop-id : i64
  32)

;: `CERT_ENHKEY_USAGE_PROP_ID`: DER SEQUENCE OF OID usage allow list.
(define enhkey-usage-prop-id : i64
  9)

;: `CERT_DISALLOWED_FILETIME_PROP_ID` stores a validation-time cutoff.
(define disallowed-filetime-prop-id : i64
  104)

;: `CERT_DISALLOWED_ENHKEY_USAGE_PROP_ID` scopes validation-time distrust.
(define disallowed-enhkey-usage-prop-id : i64
  122)

;: `CERT_NOT_BEFORE_FILETIME_PROP_ID` stores an issuance-time cutoff.
(define not-before-filetime-prop-id : i64
  126)

;: `CERT_NOT_BEFORE_ENHKEY_USAGE_PROP_ID` scopes issuance-time distrust.
(define not-before-enhkey-usage-prop-id : i64
  127)

;: Restricting properties this reader cannot translate: root program
;: certificate policies (83), name constraints (84), chain policies (105),
;: and disallowed CA FILETIME (128).
(define (unsupported-restriction? [id : i64]) : bool
  (or (= id 83) (= id 84) (= id 105) (= id 128)))

;: Reserved property header word observed in Windows registry Blobs.
(define record-reserved : i64
  1)

;: `CERT_PROT_ROOT_DISABLE_CURRENT_USER_FLAG`.
(define protect-disable-current-user : i64
  1)

;: `CERT_PROT_ROOT_DISABLE_LM_AUTH_FLAG`.
(define protect-disable-auth-root : i64
  8)

;: The certificate and restrictions of one store element.
(defstruct Element
  (der byte_buf.ByteBuf)
  (restrictions restrictions.Vec))

;: A parsed element, a framing error at a byte offset, or an element whose
;: restricting property (id) does not decode, with its certificate DER.
(defenum ElementResult
  (ElementOk Element)
  (ElementMalformed i64)
  (ElementRestrictionInvalid i64 byte_buf.ByteBuf))

;: Little-endian u32 at `offset`.
(define (u32-at [input : (& bytes)] [offset : i64]) : i64
  (let
    [out : i64 0]
    (for [index (iterator.range 0 4)]
      (set!
        out
        (bit-or
          out
          (shl
            (cast (byte_buf.bytes-ref input (+ offset index)) : i64)
            (* 8 index)))))
    out))

;: Copy a property body after the framing pass has checked its extent.
(define (property-bytes [blob : (& bytes)] [part : der.Range]) : byte_buf.ByteBuf
  (byte_buf.from-bytes (byte_buf.bytes-slice-view blob part.start part.length)))

;: Add one same-element cutoff/EKU pair. Return the invalid property id,
;: or zero on success. A zero property offset denotes absence.
(define (append-distrust!
  [out : (&mut restrictions.Vec)]
  [blob : (& bytes)]
  [clock : trust.CutoffClock]
  [time : der.Range]
  [eku : der.Range]) : i64
  (let
    [issued : bool
      (match clock
        [(trust.Issuance) true]
        [_ false])]
    [list : byte_buf.ByteBuf (property-bytes blob eku)]
    (when
      (and
        (> eku.start 0)
        (not (trust.oid-list-valid? (byte_buf.as-bytes (& list)))))
      (return
        (if issued
          not-before-enhkey-usage-prop-id
          disallowed-enhkey-usage-prop-id)))
    (if (= time.start 0)
      (when (> eku.start 0) (restrictions.push-ref! out (trust.EkuDeny list)))
      (begin
        (when
          (or (!= time.length 8) (>= (u32-at blob (+ time.start 4)) 0x80000000))
          (return
            (if issued
              not-before-filetime-prop-id
              disallowed-filetime-prop-id)))
        (restrictions.push-ref!
          out
          (trust.DisallowedAfter
            (bit-or
              (u32-at blob time.start)
              (shl (u32-at blob (+ time.start 4)) 32))
            clock
            (if (= eku.start 0)
              (trust.AllUsages)
              (trust.OnlyUsages list))))))
    0))

;: Parse one serialized store element. Records must tile the blob exactly.
(define (parse-element [blob : (& bytes)]) : ElementResult
  (let
    [size : i64 (byte_buf.bytes-length blob)]
    [position : i64 0]
    [fields : (Array der.Range 6) (make-array der.Range 6)]
    [invalid : i64 0]
    (while (< position size)
      (when (< (- size position) 12) (return (ElementMalformed position)))
      (let
        [id : i64 (u32-at blob position)]
        [length : i64 (u32-at blob (+ position 8))]
        [start : i64 (+ position 12)]
        [slot : i64
          (cond
            [(= id cert-prop-id) 0]
            [(= id enhkey-usage-prop-id) 1]
            [(= id disallowed-filetime-prop-id) 2]
            [(= id disallowed-enhkey-usage-prop-id) 3]
            [(= id not-before-filetime-prop-id) 4]
            [(= id not-before-enhkey-usage-prop-id) 5]
            [else -1])]
        (when
          (!= (u32-at blob (+ position 4)) record-reserved)
          (return (ElementMalformed (+ position 4))))
        (when
          (> length (- size start))
          (return (ElementMalformed (+ position 8))))
        (when
          (>= slot 0)
          (when
            (> (array-ref fields slot).start 0)
            (return (ElementMalformed position)))
          (set! (array-ref fields slot) (der.Range start length)))
        (when
          (and (= invalid 0) (unsupported-restriction? id))
          (set! invalid id))
        (set! position (+ start length))))
    (when (= (array-ref fields 0).length 0) (return (ElementMalformed size)))
    (let
      [certificate : byte_buf.ByteBuf
        (property-bytes blob (array-ref fields 0))]
      [out : restrictions.Vec (restrictions.with-capacity 0)]
      [allow : der.Range (array-ref fields 1)]
      (when
        (> invalid 0)
        (return (ElementRestrictionInvalid invalid certificate)))
      (when
        (> allow.start 0)
        (let
          [list : byte_buf.ByteBuf (property-bytes blob allow)]
          (unless
            (trust.oid-list-valid? (byte_buf.as-bytes (& list)))
            (return
              (ElementRestrictionInvalid enhkey-usage-prop-id certificate)))
          (restrictions.push! out (trust.EkuAllow list))))
      (set!
        invalid
        (append-distrust!
          (&mut out)
          blob
          (trust.ValidationTime)
          (array-ref fields 2)
          (array-ref fields 3)))
      (when
        (> invalid 0)
        (return (ElementRestrictionInvalid invalid certificate)))
      (set!
        invalid
        (append-distrust!
          (&mut out)
          blob
          (trust.Issuance)
          (array-ref fields 4)
          (array-ref fields 5)))
      (when
        (> invalid 0)
        (return (ElementRestrictionInvalid invalid certificate)))
      (ElementOk (Element certificate out)))))

;: Registry hive of a physical store.
(defenum Hive
  (Machine)
  (CurrentUser))

;: Subkey names of a key, bounded by a caller cap.
(defenum KeyList
  (KeysMissing)
  (KeysDenied)
  (KeysFailed i64)
  (KeysTooMany)
  (KeysMalformed)
  (Keys strings.Vec))

;: One registry value's data, bounded by a caller cap.
(defenum ValueRead
  (ValueMissing)
  (ValueDenied)
  (ValueFailed i64)
  (ValueTooLarge)
  (ValueMalformed)
  (Value byte_buf.ByteBuf))

;: Registry access: `subkeys` gets (hive, key path, max count); `value` gets
;: (hive, key path, value name, max bytes). Paths are relative to the hive.
(defstruct Registry
  (subkeys (-> Hive String i64 KeyList))
  (value (-> Hive String String i64 ValueRead)))

;: Key path of physical store `index` (0..5 Root, 6..10 Disallowed).
(define (store-path [index : i64]) : String
  (match index
    [0 "Software\\Microsoft\\SystemCertificates\\Root"]
    [1 "Software\\Policies\\Microsoft\\SystemCertificates\\Root"]
    [2 "SOFTWARE\\Microsoft\\SystemCertificates\\ROOT"]
    [3 "SOFTWARE\\Microsoft\\SystemCertificates\\AuthRoot"]
    [4 "SOFTWARE\\Policies\\Microsoft\\SystemCertificates\\Root"]
    [5 "SOFTWARE\\Microsoft\\EnterpriseCertificates\\Root"]
    [6 "Software\\Microsoft\\SystemCertificates\\Disallowed"]
    [7 "Software\\Policies\\Microsoft\\SystemCertificates\\Disallowed"]
    [8 "SOFTWARE\\Microsoft\\SystemCertificates\\Disallowed"]
    [9 "SOFTWARE\\Policies\\Microsoft\\SystemCertificates\\Disallowed"]
    [_ "SOFTWARE\\Microsoft\\EnterpriseCertificates\\Disallowed"]))

;: Hive of physical store `index`.
(define (store-hive [index : i64]) : Hive
  (if (or (= index 0) (= index 1) (= index 6) (= index 7))
    (CurrentUser)
    (Machine)))

;: Diagnostic name of physical store `index`, such as `HKLM\...\AuthRoot`.
(define (store-name [index : i64]) : String
  (str_cat.str-cat
    (match (store-hive index)
      [(Machine) "HKLM\\"]
      [(CurrentUser) "HKCU\\"])
    (store-path index)))

;: Key path of the ProtectedRoots policy key under HKLM.
(define (protected-roots-path) : String
  "SOFTWARE\\Policies\\Microsoft\\SystemCertificates\\Root\\ProtectedRoots")

;: A store element left out because a restricting property did not decode.
(defstruct Excluded
  (store String)
  (entry String)
  (property i64))

(import (vector.vector Excluded core) as excluded)

;: The loaded anchors and every element excluded on decode failure.
(defstruct SystemAnchors
  (anchors trust.Anchors)
  (excluded excluded.Vec))

;: A complete union or the first store failure.
(defenum SystemResult
  (SystemOk SystemAnchors)
  (SystemErr trust.LoadError excluded.Vec))

;: Failure naming physical store `index`.
(define (store-error [kind : trust.FailureKind] [index : i64]) : trust.LoadError
  (trust.LoadError kind (trust.WindowsStore (store-name index))))

;: Malformed-store failure for element `entry` at byte `offset`.
(define (malformed [index : i64] [entry : i64] [offset : i64]) : trust.LoadError
  (store-error
    (trust.Malformed (der.Error (der.InvalidValue) offset) entry)
    index))

;: One store element as read from the registry.
(defenum EntryRead
  (EntryOk Element)
  (EntryExcluded i64 byte_buf.ByteBuf)
  (EntryErr trust.LoadError))

;: Read and validate every DER, including entries that will be removed.
(define (read-entry
  [registry : (& Registry)]
  [index : i64]
  [name : (& str)]
  [entry : i64]
  [limits : trust.Limits]
  [remaining : (&mut i64)]) : EntryRead
  (let
    [cap : i64
      (if (< limits.max-input-bytes (deref remaining))
        limits.max-input-bytes
        (deref remaining))]
    (match (registry.value
      (store-hive index)
      (str_cat.str-cat (store-path index) "\\Certificates\\" (string.copy name))
      "Blob"
      cap)
      [(or (ValueMissing) (ValueMalformed))
        (EntryErr (malformed index entry 0))]
      [(ValueDenied) (EntryErr (store-error (trust.PermissionDenied) index))]
      [(ValueFailed status)
        (EntryErr (store-error (trust.Unreadable status) index))]
      [(ValueTooLarge) (EntryErr (store-error (trust.LimitExceeded) index))]
      [(Value blob)
        (let
          [size : i64 (byte_buf.len (& blob))]
          (when
            (> size cap)
            (return (EntryErr (store-error (trust.LimitExceeded) index))))
          (set! (deref remaining) (- (deref remaining) size))
          (match (parse-element (byte_buf.as-bytes (& blob)))
            [(ElementMalformed offset)
              (EntryErr (malformed index entry offset))]
            [(ElementRestrictionInvalid id certificate)
              (match (x509.parse-anchor-der
                (byte_buf.as-bytes (& certificate))
                limits.certificate)
                [(x509.CertificateErr error)
                  (EntryErr (store-error (trust.Malformed error entry) index))]
                [(x509.CertificateOk _) (EntryExcluded id certificate)])]
            [(ElementOk element) (EntryOk element)]))])))

;: The entries of one store, its absence, or its failure.
(defenum Listed
  (ListMissing)
  (ListOk strings.Vec)
  (ListErr trust.LoadError))

;: Subkey names in lexicographic order, independent of registry enumeration.
(define (store-entries
  [registry : (& Registry)]
  [index : i64]
  [limits : trust.Limits]) : Listed
  (match (registry.subkeys
    (store-hive index)
    (str_cat.str-cat (store-path index) "\\Certificates")
    limits.max-anchors)
    [(KeysMissing) (ListMissing)]
    [(KeysDenied) (ListErr (store-error (trust.PermissionDenied) index))]
    [(KeysFailed status)
      (ListErr (store-error (trust.Unreadable status) index))]
    [(KeysTooMany) (ListErr (store-error (trust.LimitExceeded) index))]
    [(KeysMalformed) (ListErr (malformed index -1 0))]
    [(Keys names)
      (let
        [ordered : strings.Vec names]
        (when
          (> (strings.len (& ordered)) limits.max-anchors)
          (return (ListErr (store-error (trust.LimitExceeded) index))))
        (string-sort.sort! (&mut ordered) sort.string-less?)
        (ListOk ordered))]))

;: True when `value` equals a DER in `disallowed`.
(define (disallowed? [disallowed : (& list ders.Vec)] [value : (& bytes)]) : bool
  (let
    [items : (& list (Slice byte_buf.ByteBuf)) (ders.view disallowed)]
    (for [index (iterator.range 0 (length items))]
      (when
        (trust.bytes-equal?
          (byte_buf.as-bytes (& (array-ref items index)))
          value)
        (return true))))
  false)

;: True when Root store `index` contributes under ProtectedRoots `flags`.
(define (store-enabled? [index : i64] [flags : i64]) : bool
  (and
    (or (!= index 0) (= (bit-and flags protect-disable-current-user) 0))
    (or (!= index 3) (= (bit-and flags protect-disable-auth-root) 0))))

;: A root element awaiting the union, with its store and entry number.
(defstruct Pending
  (store i64)
  (entry i64)
  (element Element))

(import (vector.vector Pending core) as pendings)

;: ProtectedRoots flags or the policy read failure.
(defenum Flags
  (FlagsOk i64)
  (FlagsErr SystemResult))

;: Read the `Flags` value of the ProtectedRoots policy; absent means 0.
(define (protected-flags [registry : (& Registry)]) : Flags
  (match (registry.value (Machine) (protected-roots-path) "Flags" 4)
    [(ValueMissing) (FlagsOk 0)]
    [(Value data)
      (if (= (byte_buf.len (& data)) 4)
        (FlagsOk (u32-at (byte_buf.as-bytes (& data)) 0))
        (FlagsErr
          (policy-fail (trust.Malformed (der.Error (der.InvalidLength) 0) -1))))]
    [(ValueMalformed)
      (FlagsErr
        (policy-fail (trust.Malformed (der.Error (der.InvalidValue) 0) -1)))]
    [(ValueDenied) (FlagsErr (policy-fail (trust.PermissionDenied)))]
    [(ValueFailed status) (FlagsErr (policy-fail (trust.Unreadable status)))]
    [(ValueTooLarge) (FlagsErr (policy-fail (trust.LimitExceeded)))]))

;: Union of enabled Root stores, minus disallowed and excluded DER.
;: max-input-bytes caps each Blob, max-total-bytes caps their combined
;: serialized size, and max-anchors caps each enumeration and the final union.
(define (system-anchors [registry : (& Registry)] [limits : trust.Limits]) : SystemResult
  (when
    (not (trust.limits-valid? limits))
    (return (system-fail (trust.InvalidLimit) (excluded.with-capacity 0))))
  (let
    [flags : i64 0]
    [remaining : i64 limits.max-total-bytes]
    [present : bool false]
    [removed : ders.Vec (ders.with-capacity 0)]
    [pending : pendings.Vec (pendings.with-capacity 0)]
    [out : trust.Anchors (trust.empty)]
    [skipped : excluded.Vec (excluded.with-capacity 0)]
    (match (protected-flags registry)
      [(FlagsOk value) (set! flags value)]
      [(FlagsErr failure) (return failure)])
    (for [index (iterator.range 0 11)]
      (when
        (or (>= index 6) (store-enabled? index flags))
        (match (store-entries registry index limits)
          [(ListMissing) unit]
          [(ListErr failure) (return (SystemErr failure skipped))]
          [(ListOk names)
            (when (< index 6) (set! present true))
            (let
              [entry : i64 0]
              (for [name (& names)]
                (match (read-entry
                  registry
                  index
                  name
                  entry
                  limits
                  (&mut remaining))
                  [(EntryErr failure) (return (SystemErr failure skipped))]
                  [(EntryExcluded id certificate)
                    (when
                      (< index 6)
                      (excluded.push!
                        skipped
                        (Excluded (store-name index) (string.copy name) id)))
                    (ders.push! removed certificate)]
                  [(EntryOk element)
                    (if (>= index 6)
                      (match (x509.parse-anchor-der
                        (byte_buf.as-bytes (& element.der))
                        limits.certificate)
                        [(x509.CertificateErr error)
                          (return
                            (SystemErr
                              (store-error (trust.Malformed error entry) index)
                              skipped))]
                        [(x509.CertificateOk _)
                          (ders.push! removed element.der)])
                      (pendings.push! pending (Pending index entry element)))])
                (+= entry 1)))])))
    (for [item (& pending)]
      (let
        [der-bytes (byte_buf.as-bytes (& item.element.der))]
        (match (x509.parse-anchor-der der-bytes limits.certificate)
          [(x509.CertificateErr error)
            (return
              (SystemErr
                (store-error (trust.Malformed error item.entry) item.store)
                skipped))]
          [(x509.CertificateOk certificate)
            (unless
              (disallowed? (& removed) der-bytes)
              (let
                [kept : restrictions.Vec (restrictions.with-capacity 0)]
                (for [restriction (& item.element.restrictions)]
                  (restrictions.push! kept (trust.copy-restriction restriction)))
                (unless
                  (trust.insert!
                    (&mut out)
                    (trust.Anchor
                      certificate
                      (trust.WindowsStore (store-name item.store))
                      kept)
                    limits)
                  (return
                    (SystemErr
                      (store-error (trust.LimitExceeded) item.store)
                      skipped)))))])))
    (cond
      [(not present) (system-fail (trust.Unavailable) skipped)]
      [(= (trust.count (& out)) 0) (system-fail (trust.Empty) skipped)]
      [else (SystemOk (SystemAnchors out skipped))])))

;: Failure of the Windows system store as a whole.
(define (system-fail [kind : trust.FailureKind] [skipped : excluded.Vec]) : SystemResult
  (SystemErr (trust.LoadError kind (trust.WindowsStore "system Root")) skipped))

;: Failure naming the ProtectedRoots policy key.
(define (policy-fail [kind : trust.FailureKind]) : SystemResult
  (SystemErr
    (trust.LoadError
      kind
      (trust.WindowsStore (str_cat.str-cat "HKLM\\" (protected-roots-path))))
    (excluded.with-capacity 0)))