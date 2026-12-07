;# RFC 4253 KEXINIT and RFC 8308 EXT_INFO. The ten lists have their wire
;# order. Entries in EXT_INFO preserve duplicates and arbitrary value bytes.
(import stdlib.ssh_wire_core as wire)
(import stdlib.ssh_message_fields as f)
(import stdlib.iterator)

;: Complete KEXINIT span, 16-byte cookie, ten ordered lists, guess bit and reserved word.
(defstruct KexInit
  (raw wire.SshSpan)
  (cookie wire.SshSpan)
  (lists (Array wire.SshNameList 10))
  (first-follows bool)
  (reserved i64))

;: One extension name and arbitrary value, both spans into the input.
(defstruct Extension
  (name wire.SshSpan)
  (value wire.SshSpan))

;: Remaining RFC 8308 pair count and encoded pairs in the original payload.
(defstruct Extensions
  (count i64)
  (pairs wire.SshSpan))

;: One ordered pair, exact end, or an invalid cursor or field.
(defenum ExtensionStep
  (:must-use)
  (Entry Extension)
  (End)
  (Invalid wire.SshWireError))

;: Decode KEXINIT after its message number. Only the two language lists may be empty.
(define (read-init!
  [d : (&mut wire.SshDecoder)]
  [v : (& bytes)]
  [lim : (& wire.SshWireLimits)]) : KexInit
  (let
    [cookie (wire.SshSpan (wire.decoder-take! d 16) 16)]
    [lists (make-array wire.SshNameList 10)]
    (for [i (iterator.range 0 10)]
      (set! (array-ref lists i) (wire.decoder-name-list! d v lim))
      (when
        (and (< i 8) (= (array-ref lists i).data.count 0))
        (wire.decoder-fail! d f.error-field d.pos)))
    (let
      [follows (wire.decoder-boolean! d v)]
      [at d.pos]
      [reserved (wire.decoder-uint32! d v)]
      (unless (= reserved 0) (wire.decoder-fail! d f.error-field at))
      (KexInit (wire.SshSpan 0 d.end) cookie lists follows reserved))))

;: EXT_INFO uses five header bytes and at least nine bytes per name/value pair.
(define (max-extension-count [lim : (& wire.SshWireLimits)]) : i64
  (/ (- lim.max-packet-length 5) 9))

;: Advance a copy of the decoded Extensions over the same source. Every yielded
;: name and value indexes that source. End requires both count and bytes exhausted.
(define (next-extension!
  [cursor : (&mut Extensions)]
  [v : (& bytes)]
  [lim : (& wire.SshWireLimits)]) : ExtensionStep
  (unless
    (and
      (f.valid-span? v (& cursor.pairs))
      (<= cursor.pairs.count (- lim.max-packet-length 5)))
    (return
      (Invalid (wire.SshWireError wire.error-length-range cursor.pairs.start))))
  (when
    (or (< cursor.count 0) (> cursor.count (max-extension-count lim)))
    (return
      (Invalid (wire.SshWireError wire.error-too-many-names cursor.pairs.start))))
  (let
    [d (wire.decoder-sub (& cursor.pairs))]
    (when
      (> cursor.count (/ cursor.pairs.count 9))
      (wire.decoder-fail! (&mut d) wire.error-truncated d.pos))
    (when
      (= cursor.count 0)
      (wire.decoder-finish! (&mut d))
      (unless d.failed (return (End))))
    (let
      [entry
        (Extension
          (f.name! (&mut d) v lim.max-string-bytes)
          (wire.decoder-string! (&mut d) v lim.max-string-bytes))]
      (when (= cursor.count 1) (wire.decoder-finish! (&mut d)))
      (when d.failed (return (Invalid d.error)))
      (set! cursor.count (- cursor.count 1))
      (set! cursor.pairs (wire.SshSpan d.pos (wire.decoder-remaining (& d))))
      (Entry entry))))

;: Validate the entire sequence without materializing the peer's list.
(define (read-extensions!
  [d : (&mut wire.SshDecoder)]
  [v : (& bytes)]
  [lim : (& wire.SshWireLimits)]) : Extensions
  (let
    [at d.pos]
    [count (wire.decoder-uint32! d v)]
    [pairs (f.rest! d)]
    [body (Extensions count pairs)]
    [cursor body]
    (when
      (> count (max-extension-count lim))
      (wire.decoder-fail! d wire.error-too-many-names at))
    (while (not d.failed)
      (match (next-extension! (&mut cursor) v lim)
        [(Entry _) unit]
        [(End) (return body)]
        [(Invalid e) (wire.decoder-fail! d e.code e.offset)]))
    body))

;: Write KEXINIT from its typed fields. Each list uses its comma-separated data span.
(define (write-init!
  [w : (&mut f.Writer)]
  [v : (& bytes)]
  [lim : (& wire.SshWireLimits)]
  [body : (& KexInit)]) : unit
  (unless (= body.cookie.count 16) (f.reject! w f.error-field))
  (f.part! w v (& body.cookie) false 16)
  (for [i (iterator.range 0 10)]
    (f.part! w v (& (array-ref body.lists i).data) true lim.max-name-list-bytes))
  (f.flag! w body.first-follows)
  (f.integer! w body.reserved 4))

;: Write each name and value in order, preserving duplicate entries.
(define (write-extensions!
  [w : (&mut f.Writer)]
  [v : (& bytes)]
  [lim : (& wire.SshWireLimits)]
  [body : (& Extensions)]) : unit
  (when
    (> body.count (max-extension-count lim))
    (f.reject! w wire.error-too-many-names))
  (f.integer! w body.count 4)
  (f.part! w v (& body.pairs) false lim.max-packet-length))