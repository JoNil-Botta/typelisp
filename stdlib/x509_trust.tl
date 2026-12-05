;# Bounded, deduplicated X.509 trust-anchor sets; no path or signature checks.
;#
;# An `Anchors` set holds owned, strictly parsed certificates. Each `Anchor`
;# keeps its source and any store-attached usage restrictions. Explicit roots
;# come from caller DER/PEM bytes (`load-der`, `load-pem`) or a caller path
;# (`load-path`). `x509_trust_linux` and `x509_trust_windows` load system
;# stores into the same type. `union` combines two sets in argument order.
;# To replace system anchors, do not load them. No source wins implicitly.
;#
;# Sets deduplicate by exact DER: the first copy keeps its source and gains the
;# restrictions of every later copy that it does not already carry. Each
;# restriction applies on its own, so a duplicate never widens trust. Loads are
;# atomic: an error returns no set.
;# Diagnostics name the source label or path and never contain certificate
;# bytes. Trust-anchor parsing admits signed certificate serials (`x509.Limits.zero-serial`)
;# because deployed roots use them; every other strict DER rule still applies.
;# Nothing here is process-global: file access goes through a `Files` value.
;#
;# ```typelisp
;# (import stdlib.byte_buf)
;# (import stdlib.x509_trust as trust)
;# (define (main) : i64
;#   (let [empty : byte_buf.ByteBuf (byte_buf.new)]
;#     (match (trust.load-pem (trust.empty) "doc" (byte_buf.as-bytes (& empty))
;#       (trust.default-limits))
;#       [(trust.AnchorsOk _) 1]
;#       [(trust.AnchorsErr error)
;#         (match error.kind
;#           [(trust.Empty) 42]
;#           [_ 1])])))
;# ```
(import stdlib.asn1_der as der)
(import stdlib.byte_buf)
(import stdlib.fs)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.pem)
(import stdlib.str_cat)
(import stdlib.string)
(import stdlib.vector)
(import stdlib.x509)
(import (vector.vector pem.Block core) as pem_blocks)

;: Certificate parse limits, anchor count, per-input bytes, total DER bytes
;: and distinct restrictions per anchor.
(defstruct Limits
  (certificate x509.Limits)
  (max-anchors i64)
  (max-input-bytes i64)
  (max-total-bytes i64)
  (max-restrictions i64))

;: 1024 anchors, 8 MiB per input, 16 MiB of anchor DER in total and 16
;: restrictions per anchor.
(define (default-limits) : Limits
  (let
    [certificate : x509.Limits (x509.default-limits)]
    (set! certificate.zero-serial true)
    (set! certificate.pem.max-certificates 1024)
    (set! certificate.pem.max-input-bytes 8388608)
    (set! certificate.pem.max-total-bytes 8388608)
    (Limits certificate 1024 8388608 16777216 16)))

;: Validate every budget before any input is read.
(define (limits-valid? [limits : Limits]) : bool
  (and
    (x509.limits-valid? limits.certificate)
    (>= limits.max-anchors 0)
    (>= limits.max-input-bytes 0)
    (>= limits.max-total-bytes 0)
    (>= limits.max-restrictions 0)))

;: Where an anchor or error came from: a caller label, a file path, or a
;: Windows physical store named `HKLM\...` / `HKCU\...`.
(defenum Source
  (Explicit String)
  (ExplicitPath String)
  (LinuxBundle String)
  (WindowsStore String))

;: The time a distrust cutoff is compared with.
(defenum CutoffClock
  (Issuance)
  (ValidationTime))

;: A cutoff can apply to all usages or a DER SEQUENCE OF OBJECT IDENTIFIER.
(defenum DeniedUsages
  (AllUsages)
  (OnlyUsages byte_buf.ByteBuf))

;: Store-attached usage restrictions; an anchor with none is unrestricted.
;: Explicit and Linux bundle anchors carry none; a store reader or a caller of
;: `add` attaches them. An anchor holds each distinct restriction once.
;: `EkuAllow` holds the exact DER `SEQUENCE OF OBJECT IDENTIFIER` of an allow
;: list (empty allows nothing). `EkuDeny` lists usages the anchor must not
;: serve. `DisallowedAfter` holds a Windows FILETIME (100 ns ticks since
;: 1601-01-01 UTC), the clock it compares against and the usages it covers.
;: Each cutoff keeps its scope when exact-DER duplicates are merged.
;: `Unrecognised` keeps a store property that
;: restricts trust but has no decoder here (property id, raw value). A path
;: validator must refuse an anchor carrying a restriction it does not know.
(defenum Restriction
  (EkuAllow byte_buf.ByteBuf)
  (EkuDeny byte_buf.ByteBuf)
  (DisallowedAfter i64 CutoffClock DeniedUsages)
  (Unrecognised i64 byte_buf.ByteBuf))

(import (vector.vector Restriction core) as restrictions)

;: One trusted certificate, its first source and its accumulated restrictions.
(defstruct Anchor
  (certificate x509.Certificate)
  (source Source)
  (restrictions restrictions.Vec))

(import (vector.vector Anchor core) as anchors)

;: Immutable anchor set; build it only with the loaders in this module.
(defstruct Anchors
  (items anchors.Vec)
  (total-bytes i64))

;: Load failure categories. `Unavailable` means no store exists; a store that
;: exists but is `Empty` is a different result. `Malformed` carries the DER
;: error and the zero-based certificate index (-1 for framing).
;: `InvalidRestriction` is an EKU restriction that is not a DER
;: `SEQUENCE OF OBJECT IDENTIFIER`.
(defenum FailureKind
  (InvalidLimit)
  (InvalidRestriction)
  (Unavailable)
  (PermissionDenied)
  (Unreadable i64)
  (Malformed der.Error i64)
  (Empty)
  (LimitExceeded))

;: A failure and the source it names.
(defstruct LoadError
  (kind FailureKind)
  (source Source))

;: A complete set or one error, never a partial set.
(defenum Result
  (AnchorsOk Anchors)
  (AnchorsErr LoadError))

;: The empty set, the starting point for explicit loads.
(define (empty) : Anchors
  (Anchors (anchors.with-capacity 0) 0))

;: Number of anchors in `set`.
(define (count [set : (& Anchors)]) : i64
  (anchors.len (& set.items)))

;: Borrow anchor `index`; out-of-range indices trap.
(define (anchor-at [set : (& set Anchors)] [index : i64]) : (& set Anchor)
  (let
    [items : (& set (Slice Anchor)) (anchors.view (& set.items))]
    (& (array-ref items index))))

;: Exact byte equality of two borrowed views.
(define (bytes-equal? [left : (& bytes)] [right : (& bytes)]) : bool
  (when
    (!= (byte_buf.bytes-length left) (byte_buf.bytes-length right))
    (return false))
  (for [index (iterator.range 0 (byte_buf.bytes-length left))]
    (when
      (!= (byte_buf.bytes-ref left index) (byte_buf.bytes-ref right index))
      (return false)))
  true)

;: First anchor at or after `from` whose encoded subject Name equals `name`,
;: or -1. Iterate by passing the previous match plus one.
(define (find-subject [set : (& set Anchors)] [name : (& bytes)] [from : i64]) : i64
  (let
    [items : (& set (Slice Anchor)) (anchors.view (& set.items))]
    (for [index
      (iterator.range
        (if (< from 0)
          0
          from)
        (length items))]
      (let
        [range : der.Range (array-ref items index).certificate.subject.encoded]
        (when
          (bytes-equal?
            (x509.view (& (array-ref items index).certificate) range)
            name)
          (return index))))
    -1))

;: First anchor at or after `from` whose subjectKeyIdentifier equals `key-id`,
;: or -1. Anchors without the extension never match.
(define (find-key-id [set : (& set Anchors)] [key-id : (& bytes)] [from : i64]) : i64
  (let
    [items : (& set (Slice Anchor)) (anchors.view (& set.items))]
    (for [index
      (iterator.range
        (if (< from 0)
          0
          from)
        (length items))]
      (let
        [range : der.Range (array-ref items index).certificate.subject-key-id]
        (when
          (and
            (> range.length 0)
            (bytes-equal?
              (x509.view (& (array-ref items index).certificate) range)
              key-id))
          (return index))))
    -1))

;: True when `list` is a canonical, nonempty-or-empty SEQUENCE OF OID.
(define (oid-list-valid? [list : (& bytes)]) : bool
  (let
    [state : der.Cursor (der.cursor 0 (byte_buf.bytes-length list))]
    [outer : der.Tlv (der.expect! list (&mut state) 0 16 true)]
    (der.finish! (&mut state))
    (let
      [inner : der.Cursor (der.cursor outer.content outer.end)]
      (while (and
        (not state.failed)
        (not inner.failed)
        (< inner.position inner.end))
        (let
          [oid : der.Tlv (der.expect! list (&mut inner) 0 6 false)]
          (when (not inner.failed) (der.oid! list (&mut inner) oid))))
      (and (not state.failed) (not inner.failed)))))

;: Index of the anchor whose certificate DER equals `der-bytes`, or -1.
(define (find-der [set : (& set Anchors)] [der-bytes : (& bytes)]) : i64
  (let
    [items : (& set (Slice Anchor)) (anchors.view (& set.items))]
    (for [index (iterator.range 0 (length items))]
      (when
        (bytes-equal?
          (byte_buf.as-bytes (& (array-ref items index).certificate.der))
          der-bytes)
        (return index)))
    -1))

;: Structural equality of two restrictions.
(define (restriction-equal? [left : (& Restriction)] [right : (& Restriction)]) : bool
  (match left
    [(EkuAllow a)
      (match right
        [(EkuAllow b)
          (bytes-equal? (byte_buf.as-bytes a) (byte_buf.as-bytes b))]
        [_ false])]
    [(EkuDeny a)
      (match right
        [(EkuDeny b) (bytes-equal? (byte_buf.as-bytes a) (byte_buf.as-bytes b))]
        [_ false])]
    [(DisallowedAfter a a-clock a-usages)
      (match right
        [(DisallowedAfter b b-clock b-usages)
          (and
            (= a b)
            (match a-clock
              [(Issuance)
                (match b-clock
                  [(Issuance) true]
                  [_ false])]
              [(ValidationTime)
                (match b-clock
                  [(ValidationTime) true]
                  [_ false])])
            (match a-usages
              [(AllUsages)
                (match b-usages
                  [(AllUsages) true]
                  [_ false])]
              [(OnlyUsages a-list)
                (match b-usages
                  [(OnlyUsages b-list)
                    (bytes-equal?
                      (byte_buf.as-bytes a-list)
                      (byte_buf.as-bytes b-list))]
                  [_ false])]))]
        [_ false])]
    [(Unrecognised a-id a)
      (match right
        [(Unrecognised b-id b)
          (and
            (= a-id b-id)
            (bytes-equal? (byte_buf.as-bytes a) (byte_buf.as-bytes b)))]
        [_ false])]))

;: True when every EKU restriction in `items` is a valid OID list.
(define (restrictions-valid? [items : (& r restrictions.Vec)]) : bool
  (for [item items]
    (match item
      [(or (EkuAllow list) (EkuDeny list)
           (DisallowedAfter _ _ (OnlyUsages list)))
        (unless (oid-list-valid? (byte_buf.as-bytes list)) (return false))]
      [_ unit]))
  true)

;: Append copies of the restrictions of `extra` that `target` lacks. Returns
;: false when `target` would hold more than `cap` restrictions.
(define (merge-restrictions!
  [target : (&mut t restrictions.Vec)]
  [extra : (& e restrictions.Vec)]
  [cap : i64]) : bool
  (for [item extra]
    (let
      [present : bool false]
      (for [kept (& target)]
        (when (restriction-equal? kept item) (set! present true)))
      (unless
        present
        (when (>= (restrictions.len (& target)) cap) (return false))
        (restrictions.push-ref! target (copy-restriction item)))))
  true)

;: Add `anchor`, merging restrictions into an existing exact-DER duplicate.
;: Returns false when a count, byte or restriction cap would be exceeded.
(define (insert! [set : (&mut set Anchors)] [anchor : Anchor] [limits : Limits]) : bool
  (let
    [size : i64 (byte_buf.len (& anchor.certificate.der))]
    [found : i64 (find-der set (byte_buf.as-bytes (& anchor.certificate.der)))]
    (when
      (>= found 0)
      (let
        [items : (&mut set (Slice Anchor)) (anchors.view-mut (&mut set.items))]
        (return
          (merge-restrictions!
            (&mut (array-ref items found).restrictions)
            (& anchor.restrictions)
            limits.max-restrictions))))
    (let
      [owned : Anchor anchor]
      [distinct : restrictions.Vec (restrictions.with-capacity 0)]
      (when
        (or
          (>= (anchors.len (& set.items)) limits.max-anchors)
          (> size (- limits.max-total-bytes set.total-bytes))
          (not
            (merge-restrictions!
              (&mut distinct)
              (& owned.restrictions)
              limits.max-restrictions)))
        (return false))
      (set! owned.restrictions distinct)
      (set! set.total-bytes (+ set.total-bytes size))
      (anchors.push! set.items owned))
    true))

;: Own a copy of one restriction.
(define (copy-restriction [item : (& Restriction)]) : Restriction
  (match item
    [(EkuAllow list) (EkuAllow (byte_buf.from-bytes (byte_buf.as-bytes list)))]
    [(EkuDeny list) (EkuDeny (byte_buf.from-bytes (byte_buf.as-bytes list)))]
    [(DisallowedAfter time clock usages)
      (DisallowedAfter
        time
        clock
        (match usages
          [(AllUsages) (AllUsages)]
          [(OnlyUsages list)
            (OnlyUsages (byte_buf.from-bytes (byte_buf.as-bytes list)))]))]
    [(Unrecognised id value)
      (Unrecognised id (byte_buf.from-bytes (byte_buf.as-bytes value)))]))

;: Own a copy of a source.
(define (copy-source [source : (& Source)]) : Source
  (match source
    [(Explicit label) (Explicit (string.copy label))]
    [(ExplicitPath path) (ExplicitPath (string.copy path))]
    [(LinuxBundle path) (LinuxBundle (string.copy path))]
    [(WindowsStore store) (WindowsStore (string.copy store))]))

;: Error result naming `source`.
(define (fail [kind : FailureKind] [source : Source]) : Result
  (AnchorsErr (LoadError kind source)))

;: Add one parsed anchor with caller restrictions. Fails with
;: InvalidRestriction for a malformed EKU list and LimitExceeded past a cap.
(define (add [set : Anchors] [anchor : Anchor] [limits : Limits]) : Result
  (let
    [source : Source (copy-source (& anchor.source))]
    (cond
      [(not (restrictions-valid? (& anchor.restrictions)))
        (fail (InvalidRestriction) source)]
      [(insert! (&mut set) anchor limits) (AnchorsOk set)]
      [else (fail (LimitExceeded) source)])))

;: Add one strict DER root from caller bytes, labelled for diagnostics.
(define (load-der
  [set : Anchors]
  [label : String]
  [input : (& bytes)]
  [limits : Limits]) : Result
  (load-der-from set (Explicit label) input limits))

;: Add one strict DER certificate under `source` with no restrictions.
(define (load-der-from
  [set : Anchors]
  [source : Source]
  [input : (& bytes)]
  [limits : Limits]) : Result
  (cond
    [(not (limits-valid? limits)) (fail (InvalidLimit) source)]
    [(= (byte_buf.bytes-length input) 0) (fail (Empty) source)]
    [(> (byte_buf.bytes-length input) limits.max-input-bytes)
      (fail (LimitExceeded) source)]
    [else
      (match (x509.parse-anchor-der input limits.certificate)
        [(x509.CertificateErr error) (fail (Malformed error 0) source)]
        [(x509.CertificateOk certificate)
          (add
            set
            (Anchor certificate source (restrictions.with-capacity 0))
            limits)])]))

;: PEM budgets for anchors: bundle caps from `limits`, blocks capped by DER.
(define (pem-limits [limits : Limits]) : pem.Limits
  (let
    [out : pem.Limits limits.certificate.pem]
    (when
      (< limits.certificate.der.max-bytes out.max-certificate-bytes)
      (set! out.max-certificate-bytes limits.certificate.der.max-bytes))
    out))

;: True when `input` holds a PEM certificate boundary line prefix.
(define (has-pem-begin? [input : (& bytes)]) : bool
  (let
    [marker : String "-----BEGIN CERTIFICATE-----"]
    [needle : (& marker bytes) (byte_buf.str-as-bytes (& marker))]
    [last : i64
      (- (byte_buf.bytes-length input) (byte_buf.bytes-length needle))]
    (for [start (iterator.range 0 (+ last 1))]
      (when
        (bytes-equal?
          (byte_buf.bytes-slice-view input start (byte_buf.bytes-length needle))
          needle)
        (return true)))
    false))

;: Add every certificate of an RFC 7468 PEM bundle atomically.
(define (load-pem
  [set : Anchors]
  [label : String]
  [input : (& bytes)]
  [limits : Limits]) : Result
  (load-pem-from set (Explicit label) input limits))

;: Add a PEM bundle under `source`; input without a certificate block is Empty.
(define (load-pem-from
  [set : Anchors]
  [source : Source]
  [input : (& bytes)]
  [limits : Limits]) : Result
  (cond
    [(not (limits-valid? limits)) (fail (InvalidLimit) source)]
    [(> (byte_buf.bytes-length input) limits.max-input-bytes)
      (fail (LimitExceeded) source)]
    [(not (has-pem-begin? input)) (fail (Empty) source)]
    [else
      (match (pem.decode-certificates input (pem-limits limits))
        [(pem.PemErr error)
          (match error.kind
            [(der.LimitExceeded) (fail (LimitExceeded) source)]
            [_ (fail (Malformed error -1) source)])]
        [(pem.PemOk blocks)
          (let
            [out : Anchors set]
            [items (pem_blocks.view (& blocks))]
            (for [index (iterator.range 0 (length items))]
              (match (x509.parse-anchor-der
                (byte_buf.as-bytes (& (array-ref items index).der))
                limits.certificate)
                [(x509.CertificateErr error)
                  (return (fail (Malformed error index) source))]
                [(x509.CertificateOk certificate)
                  (unless
                    (insert!
                      (&mut out)
                      (Anchor
                        certificate
                        (copy-source (& source))
                        (restrictions.with-capacity 0))
                      limits)
                    (return (fail (LimitExceeded) source)))]))
            (AnchorsOk out))])]))

;: Append every anchor of `extra` after those of `base`, in that order.
(define (union [base : Anchors] [extra : (& extra Anchors)] [limits : Limits]) : Result
  (let
    [out : Anchors base]
    (let
      [items (anchors.view (& extra.items))]
      (for [index (iterator.range 0 (length items))]
        (let
          [anchor : (& extra Anchor) (& (array-ref items index))]
          [copied : restrictions.Vec (restrictions.with-capacity 0)]
          (unless
            (restrictions-valid? (& anchor.restrictions))
            (return (fail (InvalidRestriction) (copy-source (& anchor.source)))))
          (for [item (& anchor.restrictions)]
            (restrictions.push! copied (copy-restriction item)))
          ;; Certificates are move-only, so the copy re-parses the exact DER.
          (match (x509.parse-anchor-der
            (byte_buf.as-bytes (& anchor.certificate.der))
            limits.certificate)
            [(x509.CertificateErr error)
              (return
                (fail (Malformed error index) (copy-source (& anchor.source))))]
            [(x509.CertificateOk certificate)
              (unless
                (insert!
                  (&mut out)
                  (Anchor certificate (copy-source (& anchor.source)) copied)
                  limits)
                (return (fail (LimitExceeded) (copy-source (& anchor.source)))))]))))
    (AnchorsOk out)))

;: Outcome of one bounded whole-file read.
(defenum FileRead
  (FileMissing)
  (FileDenied)
  (FileFailed i64)
  (FileTooLarge)
  (FileBytes byte_buf.ByteBuf))

;: File access used by path and system-bundle loaders; tests inject their own.
;: `read` receives a path and a byte cap.
(defstruct Files
  (read (-> String i64 FileRead)))

;: Linux/Windows EACCES/ERROR_ACCESS_DENIED style status for a denied open.
(define (denied-status? [status : i64]) : bool
  (cfg windows (= status 5) (= status 13)))

;: Read `path` through the host filesystem, refusing files over `cap` bytes
;: and anything that is not a regular file (a FIFO would block the read).
;: Symlinks are followed as by a normal open.
(define (host-read [path : String] [cap : i64]) : FileRead
  (let
    [probe : fs.FsFileMetadataProbe (fs.file-metadata-probe (& path))]
    (cond
      [(io.status-expected-absence? probe.status) (FileMissing)]
      [(denied-status? probe.status) (FileDenied)]
      [(!= probe.status 0) (FileFailed probe.status)]
      [(!= probe.kind fs.fs-file-kind-regular-code) (FileFailed -1)]
      [(> probe.size cap) (FileTooLarge)]
      [else
        (match (io.try-read-file (& path))
          [(io.OkIoBytes contents)
            (if (> (byte_buf.len (& contents)) cap)
              (FileTooLarge)
              (FileBytes contents))]
          [(io.ErrIoBytes (io.IoNotFound _)) (FileMissing)]
          [(io.ErrIoBytes (io.IoPermissionDenied _)) (FileDenied)]
          [(io.ErrIoBytes (io.IoSystemCode code _)) (FileFailed code)]
          [(io.ErrIoBytes _) (FileFailed -1)])])))

;: The host filesystem adapter.
(define (host-files) : Files
  (Files host-read))

;: Add the certificates of a file read through `files`: DER when the first
;: byte is a SEQUENCE tag (0x30), otherwise a PEM bundle. `missing` is the
;: kind reported for an absent file.
(define (load-file
  [set : Anchors]
  [source : Source]
  [path : String]
  [files : (& Files)]
  [limits : Limits]) : Result
  (if (not (limits-valid? limits))
    (fail (InvalidLimit) source)
    (match (files.read path limits.max-input-bytes)
      [(FileMissing) (fail (Unavailable) source)]
      [(FileDenied) (fail (PermissionDenied) source)]
      [(FileFailed status) (fail (Unreadable status) source)]
      [(FileTooLarge) (fail (LimitExceeded) source)]
      [(FileBytes contents)
        (let
          [input : (& contents bytes) (byte_buf.as-bytes (& contents))]
          (if (and
            (> (byte_buf.bytes-length input) 0)
            (= (byte_buf.bytes-ref input 0) (cast 0x30 : u8)))
            (load-der-from set source input limits)
            (load-pem-from set source input limits)))])))

;: Add the DER or PEM roots of a caller-chosen file.
(define (load-path
  [set : Anchors]
  [path : String]
  [files : (& Files)]
  [limits : Limits]) : Result
  (load-file set (ExplicitPath (string.copy (& path))) path files limits))

;: Human-readable diagnostic naming the source and the failure, without bytes.
(define (error-message [error : (& LoadError)]) : String
  (let
    [where : String
      (match (& error.source)
        [(Explicit label)
          (str_cat.str-cat "explicit anchor " (string.copy label))]
        [(ExplicitPath path)
          (str_cat.str-cat "anchor file " (string.copy path))]
        [(LinuxBundle path)
          (str_cat.str-cat "system bundle " (string.copy path))]
        [(WindowsStore store)
          (str_cat.str-cat "Windows store " (string.copy store))])]
    [what : String
      (match (& error.kind)
        [(InvalidLimit) "invalid limits"]
        [(InvalidRestriction) "malformed usage restriction"]
        [(Unavailable) "unavailable"]
        [(PermissionDenied) "permission denied"]
        [(Unreadable _) "unreadable"]
        [(Malformed _ _) "malformed certificate data"]
        [(Empty) "contains no certificates"]
        [(LimitExceeded) "exceeds the anchor limits"])]
    (str_cat.str-cat where ": " what)))